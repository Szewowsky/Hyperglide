import Combine
import Foundation
import GlideCore
import os

private let interpretationLog = Logger(subsystem: "app.hyperglide", category: "shelf-interpretation")

/// A short spoken command Glide runs itself, without the model.
enum LocalCommand: Equatable, Sendable {
    case glide(GlideVoiceCommand)
    case screenStudio(ScreenStudioCommand)
    case help, settings

    /// The local command `text` is, or nil for free-form text meant for the agent. `strict` leaves out what is recognized
    /// only by correcting a mishearing or refusing an incomplete paste: the user may give such a phrase a meaning of
    /// their own (`CommandAlias`), and that one wins. Both languages count, whatever the interface language; `english` off
    /// leaves the Polish commands alone.
    static func recognize(_ text: String, strict: Bool = false, english: Bool = true) -> LocalCommand? {
        let written = recognizeAsWritten(text, strict: strict, english: english)
        guard !strict, written.map(\.isUnclear) ?? true else { return written }
        return recognizeAsHeard(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? written
    }

    /// A Polish command whose words are written as they sound (`HeardSpelling`), the same one as spelled right. Never a
    /// hint: an unclear sentence stays where it was. The dictated words come from `text`, not from the corrected copy.
    private static func recognizeAsHeard(_ text: String) -> LocalCommand? {
        guard let corrected = HeardSpelling.corrected(text),
              let command = recognizeAsWritten(corrected, strict: false, english: false), !command.isUnclear else { return nil }
        let dictation: String
        switch command {
        case .glide(.draftT3(let words)), .glide(.note(.save(_, let words))): dictation = words
        default: dictation = ""
        }
        guard !dictation.isEmpty else { return HeardSpelling.isPlain(text) ? command : nil }

        // Both texts have the same words between the same separators, so the dictation is found by counting them.
        guard corrected.hasSuffix(dictation) else { return nil }
        let start = corrected.index(corrected.endIndex, offsetBy: -dictation.count)
        let dictated = GlideVoiceCommand.tokenize(corrected).filter { $0.range.lowerBound >= start }
        let lead = corrected.distance(from: start, to: dictated.first?.range.lowerBound ?? corrected.endIndex)
        let first = GlideVoiceCommand.tokenize(text).suffix(dictated.count).first?.range.lowerBound ?? text.endIndex
        let own = text[text.index(first, offsetBy: -lead)...]
        // A command broken by a full stop or a colon has the dictation already in it (“Fpisz w T3. Kot śpi.”).
        let order = text[..<own.startIndex].trimmingCharacters(in: CharacterSet(charactersIn: " :.,-–—\n"))
        guard HeardSpelling.isPlain(order), !order.contains(where: { ".:;!\n".contains($0) }),
              own.first != "?", own.first != "？" else { return nil }
        switch command {
        case .glide(.draftT3): return .glide(.draftT3(String(own)))
        case .glide(.note(.save(let kind, _))): return .glide(.note(.save(kind, String(own))))
        default: return nil
        }
    }

    private static func recognizeAsWritten(_ text: String, strict: Bool, english: Bool) -> LocalCommand? {
        let phrase = ProductName.canonicalized(ScreenStudioCommand.normalizedWords(text)).joined(separator: " ")
        if helpPhrases.contains(phrase) { return .help }
        if ["ustawienia hyperglide", "otworz ustawienia hyperglide", "pokaz ustawienia hyperglide"].contains(phrase) {
            return .settings
        }
        if let command = GlideVoiceCommand.parse(text, tolerant: !strict) { return .glide(command) }
        if let command = ScreenStudioCommand.parse(text) { return .screenStudio(command) }
        return english ? EnglishCommand.parse(text, tolerant: !strict) : nil
    }

    /// See `NoteCommand.withDestination`.
    var withDestination: LocalCommand {
        guard case .glide(.note(let note)) = self else { return self }
        return .glide(.note(note.withDestination))
    }

    /// Refused with a hint about how to say a paste.
    var isShelfPasteHint: Bool {
        switch self {
        case .glide(.clarifyShelfPaste), .glide(.clarifyPasteSource): return true
        default: return false
        }
    }

    /// Refused with a hint instead of run.
    private var isUnclear: Bool {
        isShelfPasteHint || self == .glide(.clarifyNote) || self == .glide(.clarifyShelfTransfer)
    }

    /// A choice of model or of its reasoning level. `AppDelegate` asks this of the expanded text before it ends a clip
    /// (`supersedeAstraClip`): such a command meets the clip still running, and the one activation rule refuses it,
    /// instead of ending the clip first.
    var changesModelOrEffort: Bool {
        switch self {
        case .glide(.selectModel), .glide(.effort): return true
        default: return false
        }
    }

    /// `recognize(text)?.changesModelOrEffort`, for the already expanded text (aliases included).
    static func changesModelOrEffort(_ text: String) -> Bool { recognize(text)?.changesModelOrEffort ?? false }

    static let helpPhrases: Set<String> = [
        "pokaz komendy", "pokaz polecenia", "pokaz komendy glosowe", "pokaz polecenia glosowe",
        "pomoc glosowa", "komendy glosowe", "polecenia glosowe", "lista komend", "jakie sa komendy",
    ]
}

/// The side effects that leave Glide: T3 Code and Screen Studio. Tests pass closures; `live()` uses the real apps.
struct LocalCommandActions {
    typealias Approval = @MainActor () async throws -> Void
    /// Opens T3 Code and, with a draft, prepares it in the prompt field without sending. Returns Polish feedback.
    var openT3: @MainActor (_ draft: String?, _ approveInsertion: Approval?) async throws -> String
    /// Runs one Screen Studio command once (never retried). Returns Polish feedback.
    var screenStudio: @MainActor (ScreenStudioCommand, Approval?) async throws -> String
    typealias NoteAction = @MainActor (NoteCommand, NoteShelf.Approval?) async throws -> String
    var note: NoteAction
    var bindActiveT3: (@MainActor () -> NoteAction)? = nil
    typealias EntryAction = @MainActor (_ entry: ClipNote?, _ approve: NoteShelf.Approval?) async throws -> String
    /// Prepares a typed Shelf command for `LocalCommandRouter.runShelf`. Called at once, its result after the approvals.
    var bindEntry: @MainActor (NoteCommand) -> EntryAction = { _ in
        { _, _ in throw T3VoiceActionError.shelfFieldUnavailable }
    }
    /// For a paste that names no destination, with the place where the user worked. Without it only the T3 Code in front
    /// takes such a paste.
    var bindPaste: (@MainActor (CommandTargetReading?) -> NoteAction)? = nil
    /// `bindPaste` for `runShelf`: also with the entry the command was made for.
    var bindPasteEntry: (@MainActor (CommandTargetReading, ClipNote?) -> NoteAction)? = nil
    typealias PreparedPaste = @MainActor (NoteCommand, ClipNote?, NoteShelf.Approval?) async throws -> String
    /// `bindPasteEntry` for a paste that is still being interpreted: called at the submit, before the entry is known.
    var preparePaste: (@MainActor (CommandTargetReading) -> PreparedPaste)? = nil
    /// The same for the conversation of T3 Code in front at the submit (`NoteShelf.prepareActiveT3`); nil without one.
    var prepareActiveT3: (@MainActor () -> PreparedPaste?)? = nil

    @MainActor
    static func live(screenStudio: ScreenStudioControl? = nil, notes: NoteShelf) -> LocalCommandActions {
        let control = screenStudio ?? ScreenStudioControl()
        return LocalCommandActions(
            openT3: { try await T3VoiceAction.open(draft: $0, approveInsertion: $1) },
            screenStudio: { try await control.perform($0, approve: $1) },
            note: { try await notes.perform($0, approve: $1) },
            bindActiveT3: { notes.bindActiveT3() },
            bindEntry: { notes.bindEntry($0) },
            bindPaste: { notes.bindPaste(target: $0) },
            bindPasteEntry: { notes.bindPaste(target: $0, entry: $1) },
            preparePaste: { notes.preparePaste(target: $0, pinsWindow: true) },
            prepareActiveT3: { notes.prepareActiveT3() }
        )
    }
}

/// Routes recognized voice commands to local actions; everything else goes to the agent.
///
/// `handle` answers synchronously: true when the text was a local command (or was held back because a
/// local command is still running), false when it should go to the agent. A recognized command that
/// fails is reported through `feedback(_, true)` and never handed to the model. One local command runs
/// at a time. While the agent works, commands that would change the model, take a window or ask for a
/// confirmation are refused. A model is chosen through the one activation rule
/// (`AppSettings.requestModelSelection`): the command waits for its check and says "Model: …" only after the model
/// was activated.
///
/// A request for the Shelf that the grammar doesn't know may be interpreted by the active model first
/// (`ShelfInterpretationSource`, spec 2026-12-22). That turn is the router's own: the agent never hears of it, and whatever
/// goes wrong ends in the same local hint as without a model.
@MainActor
final class LocalCommandRouter {
    private enum Stage { case idle, confirming, running, interpreting }

    private let settings: AppSettings
    private let confirm: @MainActor (String, ConsentAnswer) async -> Bool
    private let hideBar: @MainActor () -> Void
    private let openSettings: @MainActor () -> Void
    private let clearDrawings: @MainActor () -> Void
    private let newConversation: @MainActor () -> Void
    private let setRecording: @MainActor (Bool) -> Void
    private let setConversation: @MainActor (Bool) -> Void
    private let setStandby: @MainActor (Bool) -> Void
    private let feedback: @MainActor (String, Bool) -> Void
    private let onMissingPermission: (@MainActor (PermissionRequirement, String?) -> Void)?
    private let actions: LocalCommandActions
    private let perf: PerfTrace
    private let keys: APIKeyStore
    /// A model the one activation rule refused: the settings of its service and the reason, together.
    private let openAISetup: @MainActor (_ target: SettingsAITarget, _ problem: String) -> Void
    private let shouldHideBarOnRecordingStart: @MainActor () -> Bool

    private var stage: Stage = .idle {
        didSet {
            if stage == .idle {
                target = nil
                currentRawRequest = nil
            }
        }
    }
    /// Original command text being handled, kept so a missing permission can preserve it in the bar field.
    private var currentRawRequest: String?
    /// Where the user worked when they gave the command now running. It belongs to this attempt alone, also while its
    /// confirmation card waits: a later reading changes nothing here. It may still be under way; the command doesn't wait
    /// for it. Nil without a command.
    private(set) var target: CommandTargetReading?
    /// Bumped by every start and by `cancel()`: a confirmation answered after a cancel is ignored.
    private var generation = 0
    /// The running async command, for tests to await.
    private(set) var currentTask: Task<Void, Never>?
    /// The running command's timings; nil once finished, so it is finished once.
    private var trace: PerfTrace.ID?
    /// A model choice of this router waits for its check (`AppSettings.requestModelSelection`).
    private var selectingModel = false
    /// The attempt (`generation`) that last marked recording through `setRecording`: a start that failed after a Stop
    /// takes back only its own mark, never a newer one.
    private var recordingMark: Int?
    /// How requests for the Shelf are interpreted; nil: never.
    private let interpretation: ShelfInterpretationSource?
    /// The interpretation whose answer is awaited (`Stage.interpreting`).
    private struct Interpreting {
        let channel: ShelfInterpretationChannel
        /// The group of commands the sentence asks for.
        let family: CommandFamily
        let restore: () -> Void
        /// Checked against `now` before every request and before the command runs: the timer may come late.
        let deadline: ContinuousClock.Instant
        let now: @MainActor () -> ContinuousClock.Instant
        let timer: Task<Void, Never>
        /// Another model or address, AI or the interpretation turned off, also when it is put back at once.
        let changes: AnyCancellable
        /// The list may have left this Mac.
        var hasSent = false
    }
    private var interpreting: Interpreting?

    var isBusy: Bool { stage != .idle }

    init(settings: AppSettings,
         confirm: @escaping @MainActor (String) async -> Bool = { _ in false },
         confirmAnswer: (@MainActor (String, ConsentAnswer) async -> Bool)? = nil,
         hideBar: @escaping @MainActor () -> Void,
         openSettings: @escaping @MainActor () -> Void,
         clearDrawings: @escaping @MainActor () -> Void,
         newConversation: @escaping @MainActor () -> Void = {},
         setRecording: @escaping @MainActor (Bool) -> Void,
         setConversation: @escaping @MainActor (Bool) -> Void,
         setStandby: @escaping @MainActor (Bool) -> Void = { _ in },
         feedback: @escaping @MainActor (String, Bool) -> Void,
         onMissingPermission: (@MainActor (PermissionRequirement, String?) -> Void)? = nil,
         actions: LocalCommandActions? = nil,
         perf: PerfTrace = .shared,
         keys: APIKeyStore? = nil,
         openAISetup: @escaping @MainActor (_ target: SettingsAITarget, _ problem: String) -> Void = { _, _ in },
         shouldHideBarOnRecordingStart: (@MainActor () -> Bool)? = nil,
         interpretation: ShelfInterpretationSource? = nil) {
        self.interpretation = interpretation
        self.perf = perf
        self.keys = keys ?? .shared
        self.openAISetup = openAISetup
        self.shouldHideBarOnRecordingStart = shouldHideBarOnRecordingStart ?? { !GlideStudioMode.shared.showCommandBarInCapture }
        self.settings = settings
        self.confirm = confirmAnswer ?? { question, _ in await confirm(question) }
        self.hideBar = hideBar
        self.openSettings = openSettings
        self.clearDrawings = clearDrawings
        self.newConversation = newConversation
        self.setRecording = setRecording
        self.setConversation = setConversation
        self.setStandby = setStandby
        self.feedback = feedback
        self.onMissingPermission = onMissingPermission
        self.actions = actions ?? .live(notes: NoteShelf(settings: settings))
    }

    // MARK: Entry points

    /// `target` is where the user worked when they gave the command (`CommandTargetTracker`). `isFromAssistantShortcut`: see
    /// `assessShelfRequest`.
    func handle(_ text: String, agentBusy: Bool, target: CommandTargetReading? = nil, isFromAssistantShortcut: Bool = false,
                preserveDraft: @escaping (String) -> Void = { _ in }) -> Bool {
        supersedeInterpretation()
        let parse = perf.begin(.localCommandParse)
        let recognized = LocalCommand.recognize(text)
        perf.end(parse)
        // Only what the grammar doesn't know, or refuses as an unclear Shelf command.
        if recognized == nil || recognized == .glide(.clarifyShelfTransfer), !isBusy, !agentBusy,
           recognized != nil || !isInstantCommand(text),
           startInterpretation(of: text, isFromAssistantShortcut: isFromAssistantShortcut, target: target,
                               restore: { preserveDraft(text) }) {
            return true
        }
        guard let command = recognized else {
            guard isBusy else { return false }
            feedback(stage == .confirming ? Messages.busyConfirming : Messages.busyFreeText, true)
            perf.finish(perf.takeSubmitted(.local), .refused)
            return true
        }
        let request = perf.takeSubmitted(.local)
        let restore: () -> Void = {
            switch command {
            case .glide(.draftT3), .glide(.note(.save)), .glide(.note(.draftT3)), .glide(.note(.paste)),
                 .glide(.clarifyNote), .glide(.clarifyShelfTransfer), .glide(.clarifyShelfPaste),
                 .glide(.clarifyPasteSource):
                preserveDraft(text)
            default: break
            }
        }
        if command == .glide(.clarifyNote) || command == .glide(.clarifyShelfTransfer) || command.isShelfPasteHint {
            restore()
        }
        if command == .help {
            feedback(Messages.help, false)
            perf.finish(request, .done)
            return true
        }
        if isBusy {
            restore()
            feedback(stage == .confirming ? Messages.busyConfirming : Messages.busy, true)
            perf.finish(request, .refused)
            return true
        }
        if agentBusy, let reason = Self.refusalDuringAgent(command) {
            restore()
            feedback(reason, true)
            perf.finish(request, .refused)
            return true
        }
        trace = request
        perf.runsLocally(request)
        self.target = target
        self.currentRawRequest = text
        run(command, restore: restore)
        if !isBusy { // Otherwise the command's task finishes it; a refusal did already.
            self.target = nil
            finishTrace(.done)
        }
        return true
    }

    /// What D1a says about `text`, the text `handle` gets. `isFromAssistantShortcut` (`AppSettings.isAssistantShortcut` of the
    /// words the user gave) tells where it comes from: the expansion of an own shortcut to the assistant never qualifies.
    func assessShelfRequest(_ text: String, isFromAssistantShortcut: Bool) -> ShelfRequestAssessment {
        GlideVoiceCommand.assessShelfRequest(text, isFromAssistantShortcut: isFromAssistantShortcut)
    }

    /// Runs a Shelf command that is already typed. No text went through `AppSettings.commandRequest`, so the commands that
    /// are off are checked here. Only paste, copy and show run. `entry` is the entry the command was made for, as it was
    /// then; without it only `show` runs, which names none. A paste without a destination goes where the user worked
    /// (`target`), and without a `target` only into the T3 Code in front. With “confirm every change” showing the Shelf asks too.
    /// `prepared` is a paste already bound to its place (`LocalCommandActions.preparePaste`, `prepareActiveT3`): it decides
    /// also for the conversation of T3 Code that was in front. With `choice` pasting and copying ask in any case, and the
    /// question starts with it: it names the entry that only the model picked.
    /// True when it started; otherwise the reason was said and nothing ran. `restore` runs after a refusal and a failure.
    @discardableResult
    func runShelf(_ command: NoteCommand, entry: ClipNote?, agentBusy: Bool, target: CommandTargetReading? = nil,
                  prepared: LocalCommandActions.PreparedPaste? = nil, choice: String? = nil,
                  restore: @escaping () -> Void = {}) -> Bool {
        let local = LocalCommand.glide(.note(command))
        let isAllowed: Bool
        switch command {
        case .show: isAllowed = true
        case .select, .copyLatest, .copyEntry, .paste, .draftT3: isAllowed = entry != nil
        case .save: isAllowed = false
        }
        let refusal: String?
        if !isAllowed {
            refusal = L10n.tr("notes.transfer_help")
        } else if let family = CommandFamily(local), settings.disabledCommands.contains(family) {
            refusal = L10n.tr("alias.disabled.message")
        } else if isBusy {
            refusal = stage == .confirming ? Messages.busyConfirming : Messages.busy
        } else {
            refusal = agentBusy ? Self.refusalDuringAgent(local) : nil
        }
        if let refusal {
            restore()
            feedback(refusal, true)
            return false
        }
        self.target = target
        let action: LocalCommandActions.EntryAction
        if case .draftT3(_, _, _, _, true) = command.withDestination, let prepared {
            action = { entry, approve in try await prepared(command, entry, approve) }
        } else if case .paste = command, let target, let bindPasteEntry = actions.bindPasteEntry {
            let paste = bindPasteEntry(target, entry)
            action = { _, approve in try await paste(command, approve) }
        } else {
            action = actions.bindEntry(command)
        }
        runAsync({ router in
            guard router.settings.confirmEveryChange || choice != nil else { return try await action(entry, nil) }
            switch command {
            case .show, .select: try await router.approveChange(L10n.tr("local_change.shelf.show"))
            default: break // `NoteShelf` asks, with the entry in the question.
            }
            return try await action(entry) { question in
                try await router.approveChange([choice, question].compactMap { $0 }.joined(separator: "\n"),
                                               answer: await Self.answer(to: question, for: local, target: target))
            }
        }, onError: restore)
        return true
    }

    /// Stop ends the current attempt at once. A command waiting for confirmation is cancelled;
    /// a model choice waiting for its check ends through `onCancel` (nothing changes, the previous model stays). A
    /// command sent to T3 Code, Screen Studio or the notes is invalidated: its task is cancelled (their own
    /// cancellation points stop what has not happened yet), and a late answer changes no state, says nothing and is
    /// never retried. What already happened is not undone, nor is a started recording stopped.
    func cancel() {
        switch stage {
        case .idle:
            return
        case .interpreting:
            endInterpretation()
            feedback(L10n.tr("shelf.interpret.stopped"), false)
            finishTrace(.stopped)
        case .confirming:
            invalidate()
            feedback(Messages.cancelled, false)
            finishTrace(.stopped)
        case .running:
            // Still this router's choice (a newer one from a bar already ended it): ends it through `onCancel`.
            if selectingModel { return settings.cancelModelSelection() }
            invalidate()
            feedback(Messages.stopped, false)
            finishTrace(.stopped)
        }
    }

    /// Ends the current attempt: its task is cancelled and every later step of it sees a stale `generation`. The task
    /// stays in `currentTask`, for tests to await its end.
    private func invalidate() {
        generation += 1
        stage = .idle
        currentTask?.cancel()
    }

    /// The attempt `token` is still the current one.
    private func isCurrent(_ token: Int) -> Bool { token == generation && !Task.isCancelled }

    /// Sets the recording flag for the attempt `token`.
    private func markRecording(_ on: Bool, _ token: Int) {
        recordingMark = token
        setRecording(on)
    }

    // MARK: Interpretation (spec 2026-12-22)

    /// A newer request (another command, a task, a new conversation) takes over: an answer still awaited is dropped without
    /// a word. Nothing else is touched.
    func supersedeInterpretation() {
        guard stage == .interpreting else { return }
        endInterpretation()
        finishTrace(.steered)
    }

    /// The agent's own instant commands (“kopiuj”, “otwórz Safari”) keep the words they know.
    private func isInstantCommand(_ text: String) -> Bool {
        let now = Date()
        return settings.instantCommands && InstantCommands.actions(for: text, frontmostBundleID: "com.apple.Safari",
                                                                   lastScroll: (at: now, dy: 1), now: now,
                                                                   tolerant: true) != nil
    }

    /// Asks the model which Shelf command `text` means, when every condition of D1 holds. False when one doesn't: nothing
    /// was sent or said, and the text goes where it always went.
    private func startInterpretation(of text: String, isFromAssistantShortcut: Bool, target: CommandTargetReading?,
                                     restore: @escaping () -> Void) -> Bool {
        guard let interpretation, settings.modelInterpretsCommands,
              !CommandFamily.shelfInterpretation.isSubset(of: settings.disabledCommands),
              text.count <= ShelfInterpretationRequest.maxUtteranceLength,
              assessShelfRequest(text, isFromAssistantShortcut: isFromAssistantShortcut).allowsInterpretation,
              // An unclear number or destination: no answer could be checked, so nothing is sent.
              let facts = GlideVoiceCommand.shelfRequestFacts(text),
              let channel = interpretation.channel() else { return false }
        trace = perf.takeSubmitted(.local)
        perf.runsLocally(trace)
        // The sentence already names the operation: nothing is sent for one that is off.
        guard !settings.disabledCommands.contains(facts.operation.family) else {
            refuseInterpretation(L10n.tr("alias.disabled.message"), restore: restore)
            return true
        }
        // The place is taken now, as for a command the grammar knows: the count of the user's input starts at the submit, and
        // nothing that comes in front while the model answers can become the place. Without one the model isn't asked.
        var paste: LocalCommandActions.PreparedPaste?
        if facts.operation == .paste, facts.destination == .here || facts.isCurrentThread {
            paste = facts.isCurrentThread ? actions.prepareActiveT3?() : target.flatMap { actions.preparePaste?($0) }
            guard paste != nil else {
                refuseInterpretation(L10n.tr("notes.transfer_help"), restore: restore)
                return true
            }
        }
        // Said once before the first list goes out. The words wait in the field: sending them again is the user's choice.
        guard settings.hasSeenInterpretationNotice else {
            settings.markInterpretationNoticeSeen()
            refuseInterpretation(L10n.tr("shelf.interpret.notice"), restore: restore)
            return true
        }

        feedback(L10n.tr("shelf.interpret.working"), false)
        stage = .interpreting
        generation += 1
        let token = generation
        self.target = target
        let model = settings.model
        let changes = Publishers.MergeMany(
            settings.$model.filter { $0 != model }.map { _ in () }.eraseToAnyPublisher(),
            settings.$aiActivationState.filter { $0 != .activated }.map { _ in () }.eraseToAnyPublisher(),
            settings.$modelInterpretsCommands.filter { !$0 }.map { _ in () }.eraseToAnyPublisher(),
            settings.$providerBaseURLs.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$activeAgentModelOverride.filter { $0 != nil }.map { _ in () }.eraseToAnyPublisher()
        ).sink { [weak self] in MainActor.assumeIsolated { self?.interpretationFailed(token) } }
        let limit = interpretation.timeLimit
        let deadline = interpretation.now() + limit
        // Its own task: a transport that ignores cancellation can't hold the hint back.
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.interpretationFailed(token)
        }
        interpreting = Interpreting(channel: channel, family: facts.operation.family, restore: restore, deadline: deadline,
                                    now: interpretation.now, timer: timer, changes: changes)
        let prepared = paste
        currentTask = Task { [weak self] in
            await self?.interpret(text, facts: facts, from: interpretation, over: channel, token: token, target: target,
                                  paste: prepared, restore: restore)
        }
        return true
    }

    private func refuseInterpretation(_ message: String, restore: () -> Void) {
        restore()
        feedback(message, true)
        finishTrace(.refused)
    }

    private func interpret(_ text: String, facts: ShelfRequestFacts, from source: ShelfInterpretationSource,
                           over channel: ShelfInterpretationChannel, token: Int, target: CommandTargetReading?,
                           paste: LocalCommandActions.PreparedPaste?, restore: @escaping () -> Void) async {
        guard isInterpreting(token) else { return }
        let started = ContinuousClock.now
        do {
            if facts.operation == .paste, facts.destination == .here {
                // Read at the submit. A place nobody could read takes no paste, so there is nothing to ask for.
                let place = try await target?.value(within: source.placeLimit)
                guard isInterpreting(token) else { return }
                guard let place, !place.isT3 || place.windowNumber != nil else { return interpretationFailed(token) }
            }
            let contents = try await source.contents()
            guard isInterpreting(token) else { return }
            guard let plan = ShelfInterpretationPlan(utterance: text, facts: facts, contents: contents,
                                                     makeRef: { source.makeRef() }) else { return interpretationFailed(token) }
            // Returns only after the model has finished: nothing of a reply under way is ever looked at.
            let reply = try await channel.interpreter.interpret(plan.request) { [weak self] in
                guard await self?.maySendList(token) == true else { throw ShelfInterpretationFailure.connectionChanged }
            }
            guard isInterpreting(token) else { return }
            let elapsed = started.duration(to: .now)
            interpretationLog.info("Answered in \(String(describing: elapsed), privacy: .public)")
            guard let answer = plan.answer(to: reply), mayGoOn else { return interpretationFailed(token) }
            finishInterpreting()
            if !runShelf(answer.command, entry: answer.entry, agentBusy: false, target: target, prepared: paste,
                         choice: answer.choice, restore: restore) {
                finishTrace(.refused)
            }
        } catch {
            interpretationFailed(token, error as? ShelfInterpretationFailure)
        }
    }

    private func isInterpreting(_ token: Int) -> Bool { stage == .interpreting && isCurrent(token) }

    /// In time, with the asked group and the interpretation still on and the connection unchanged.
    private var mayGoOn: Bool {
        guard let interpreting else { return false }
        return interpreting.now() < interpreting.deadline && settings.modelInterpretsCommands
            && !settings.disabledCommands.contains(interpreting.family) && interpreting.channel.isCurrent()
    }

    /// Asked by the transport right before each request of the attempt `token`.
    private func maySendList(_ token: Int) -> Bool {
        guard stage == .interpreting, token == generation, mayGoOn else { return false }
        interpreting?.hasSent = true
        return true
    }

    /// Every failure of the attempt `token`: a hint with the words back in the field. It says that nothing was sent only
    /// while that is true of the list too.
    private func interpretationFailed(_ token: Int, _ failure: ShelfInterpretationFailure? = nil) {
        guard stage == .interpreting, token == generation, let interpreting else { return }
        endInterpretation()
        // It may choose another model, which this attempt no longer listens to.
        let explanation = failure.flatMap { interpreting.channel.explanation($0) }
        interpreting.restore()
        let hint = settings.disabledCommands.contains(interpreting.family) ? L10n.tr("alias.disabled.message")
            : interpreting.hasSent ? L10n.tr("shelf.interpret.failed") : L10n.tr("notes.transfer_help")
        feedback([hint, explanation].compactMap { $0 }.joined(separator: " "), true)
        finishTrace(.error)
    }

    /// The answer is no longer awaited: whatever still comes finds a stale `generation`.
    private func endInterpretation() {
        finishInterpreting()
        invalidate()
    }

    private func finishInterpreting() {
        interpreting?.timer.cancel()
        interpreting?.changes.cancel()
        interpreting = nil
        stage = .idle
    }

    // MARK: Commands

    private func run(_ command: LocalCommand, restore: @escaping () -> Void) {
        switch command {
        case .help:
            feedback(Messages.help, false)
        case .settings:
            openSettings()
        case .glide(.hideBar):
            hideBar()
            feedback(L10n.tr("local_cmd.hide_bar"), false)
        case .glide(.clearDrawings):
            clearDrawings()
            feedback(L10n.tr("local_cmd.clear_drawings"), false)
        case .glide(.newConversation):
            newConversation()
        case .glide(.conversation(let on)):
            setConversation(on)
            if !on { feedback(L10n.tr("local_cmd.conversation_ended"), false) } // Started, the bar shows that it listens.
        case .glide(.standby(let on)):
            setStandby(on)
        case .glide(.selectModel(let id)):
            selectModel(id)
        case .glide(.effort(let level)):
            setEffort(level)
        case .glide(.openT3):
            runAsync { router in
                try await router.approval(for: command)?()
                return try await router.actions.openT3(nil, nil)
            }
        case .glide(.draftT3(let draft)):
            runAsync({ router in
                let approve = router.approval(for: command)
                if approve != nil { try await router.approveChange(L10n.tr("local_change.t3.open"), answer: .open) }
                return try await router.actions.openT3(draft, approve)
            }, onError: restore)
        case .glide(.clarifyShelfTransfer):
            feedback(L10n.tr("notes.transfer_help"), true)
        case .glide(.clarifyShelfPaste(let scope, let position, let newThread)):
            feedback(Messages.shelfPasteHelp(scope: scope, position: position, newThread: newThread), true)
        case .glide(.clarifyPasteSource):
            feedback(L10n.tr("notes.paste_source_help"), true)
        case .glide(.clarifyNote):
            feedback(L10n.tr("notes.clarify"), true)
        case .glide(.note(let note)):
            let action: LocalCommandActions.NoteAction
            if case .paste = note, let bindPaste = actions.bindPaste {
                action = bindPaste(target)
            } else if case .draftT3(_, _, _, _, true) = note.withDestination {
                action = actions.bindActiveT3?() ?? { _, _ in throw T3VoiceActionError.shelfFieldUnavailable }
            } else {
                action = actions.note
            }
            let place = target
            runAsync({ router in
                let approve: NoteShelf.Approval = { question in
                    try await router.approveChange(question, answer: await Self.answer(to: question, for: command, target: place))
                }
                return try await action(note, router.settings.confirmEveryChange ? approve : nil)
            }, onError: restore)
        case .screenStudio(.start):
            startRecording()
        case .screenStudio(let ssCommand):
            runAsync({ try await $0.actions.screenStudio(ssCommand, $0.approval(for: command)) }, then: { router, token in
                switch ssCommand {
                case .finish: router.markRecording(false, token)
                case .pause, .resume, .marker: router.markRecording(true, token)
                // Screen Studio already set the flag (`onRecordingStatus`): this newer answer owns it, so an older
                // start's late failure can't take it back.
                case .status: router.recordingMark = token
                case .start, .openControls: break
                }
            })
        }
    }

    /// Asks the one activation rule (`AppSettings.requestModelSelection`) and waits for its answer: "Model: …" only
    /// after the model was activated; a refusal is said and leads to the service's settings, changing nothing. A
    /// cancel (Stop, the bar's Cancel) or a newer choice from a bar ends the wait at once, without a word.
    private func selectModel(_ id: String) {
        // A task, a pause or a clip: refused before a bar's check is touched (a new request would end it).
        if let busy = settings.activationBusyProblem() {
            feedback(busy, true)
            finishTrace(.refused)
            return
        }
        let modelID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasActive = settings.isAIActivated && settings.model == modelID
        stage = .running
        selectingModel = true
        settings.requestModelSelection(modelID, keys: keys, onCancel: { [weak self] in
            guard let self, self.endModelSelection() else { return }
            self.finishTrace(.stopped)
        }, completion: { [weak self] problem in
            guard let self, self.endModelSelection() else { return }
            self.modelSelectionAnswered(modelID, wasActive: wasActive, problem: problem)
        })
        // For tests to await; dropped on a cancel (a check that ignores cancellation may never end).
        if selectingModel { currentTask = settings.modelSelectionTask }
    }

    /// Back to idle when this router's choice was waiting; false otherwise.
    private func endModelSelection() -> Bool {
        guard selectingModel else { return false }
        selectingModel = false
        stage = .idle
        currentTask = nil
        return true
    }

    private func modelSelectionAnswered(_ modelID: String, wasActive: Bool, problem: String?) {
        if let problem {
            feedback(problem, true)
            // Not for a task, a pause or a clip: nothing to set up, only to wait.
            if settings.activationBusyProblem() == nil { openAISetup(Self.setupTarget(for: modelID), problem) }
            finishTrace(.refused)
            return
        }
        let name = ModelChoice.displayName(for: modelID)
        var message = wasActive
            ? L10n.format("local_cmd.model_already", name)
            : L10n.format("local_cmd.model_selected", name)
        // Consent for Astra clips stays the user's own choice in Settings.
        if modelID == AppSettings.astraClipModelID, !settings.astraClipConsent {
            message += L10n.tr("local_cmd.astra_consent_hint")
        }
        feedback(message, false)
        finishTrace(.done)
    }

    /// The settings of the service `modelID` belongs to.
    static func setupTarget(for modelID: String) -> SettingsAITarget {
        .provider(ModelChoice.apiPreset(for: modelID)?.id ?? AppSettings.claudeProviderID)
    }

    private func setEffort(_ level: String) {
        // Not during a clip (its level is the one it was sent with) nor while a bar checks another model.
        if let busy = settings.activationBusyProblem() ?? (settings.checkingModelID == nil ? nil : Messages.busy) {
            feedback(busy, true)
            finishTrace(.refused)
            return
        }
        guard settings.isAIActivated else {
            feedback(L10n.tr("local_cmd.effort.no_ai"), true)
            finishTrace(.refused)
            return
        }
        let name = ModelChoice.displayName(for: settings.model)
        let options = settings.effortOptions
        guard !options.isEmpty else {
            feedback(L10n.format("local_cmd.effort.none", name), true)
            finishTrace(.refused)
            return
        }
        guard options.contains(level) else {
            let list = options.map(Self.effortLabel).joined(separator: ", ")
            feedback(L10n.format("local_cmd.effort.unsupported", name, Self.effortLabel(level), list), true)
            finishTrace(.refused)
            return
        }
        settings.selectedEffort = level
        feedback(L10n.format("local_cmd.effort.set", Self.effortLabel(level), name), false)
    }

    /// Asks first, then hides the bar (unless bar capture is allowed) and marks recording before Screen Studio starts; the
    /// mark is taken back only after a confirmed failure (`isConfirmedFailure`), never when the outcome is unknown. The
    /// attempt is checked before the question and again after it. Stopped while Screen Studio starts: a late
    /// success is left as it is (no automatic stop or status poll), a late confirmed failure takes back only this
    /// attempt's own mark, never a newer one.
    private func startRecording() {
        stage = .confirming
        generation += 1
        let token = generation
        currentTask = Task { [weak self] in
            // Stopped before the task started: no stale question, no card of a newer command dismissed.
            guard let self, self.isCurrent(token) else { return }
            let approved = await self.confirm(Messages.startConfirmation, ConsentAnswer(button: .record))
            guard self.isCurrent(token) else { return }
            guard approved else {
                self.stage = .idle
                self.feedback(L10n.tr("local_cmd.recording_declined"), false)
                self.finishTrace(.stopped)
                return
            }
            self.stage = .running
            if self.shouldHideBarOnRecordingStart() {
                self.hideBar()
            }
            self.markRecording(true, token)
            do {
                let message = try await self.actions.screenStudio(.start, nil)
                guard self.isCurrent(token) else { return }
                self.stage = .idle
                self.feedback(message, false)
                self.finishTrace(.done)
            } catch {
                let failed = Self.isConfirmedFailure(error)
                guard self.isCurrent(token) else {
                    if failed, self.recordingMark == token { self.markRecording(false, token) }
                    return
                }
                if failed { self.markRecording(false, token) }
                self.stage = .idle
                self.feedback(Self.describe(error), true)
                self.finishTrace(.error)
            }
        }
    }

    /// How a question before a local command may be approved. The command is the app's own, so its question is, too.
    private static func answer(to question: String, for command: LocalCommand, target: CommandTargetReading?) async -> ConsentAnswer {
        // Before a draft: only T3 Code opens.
        if question == L10n.tr("local_change.t3.open") { return .open }
        switch command {
        case .glide(.draftT3), .glide(.note(.draftT3)):
            return .text(question)
        case .glide(.note(.paste)):
            // Already read: the entry was matched to this place. With T3 Code in front the paste prepares a draft there.
            guard let place = try? await target?.value(within: .seconds(1)), !place.isT3 else { return .text(question) }
            return .shelfPaste(question, bundleID: place.bundleID)
        default:
            return .plain
        }
    }

    private func approveChange(_ question: String, answer: ConsentAnswer = .plain) async throws {
        let token = generation
        guard isCurrent(token) else { throw CancellationError() }
        let approved = await confirm(question, answer)
        guard isCurrent(token), approved else { throw CancellationError() }
    }

    private func approval(for command: LocalCommand) -> LocalCommandActions.Approval? {
        guard settings.confirmEveryChange, let question = changeQuestion(for: command) else { return nil }
        return { try await self.approveChange(question, answer: await Self.answer(to: question, for: command, target: nil)) }
    }

    private func changeQuestion(for command: LocalCommand) -> String? {
        switch command {
        case .glide(.openT3): return L10n.tr("local_change.t3.open")
        case .glide(.draftT3(let text)): return L10n.format("local_change.t3.draft", text)
        case .screenStudio(let action):
            switch action {
            case .pause: return L10n.tr("local_change.studio.pause")
            case .resume: return L10n.tr("local_change.studio.resume")
            case .marker: return L10n.tr("local_change.studio.marker")
            case .finish: return L10n.tr("local_change.studio.finish")
            case .openControls: return L10n.tr("local_change.studio.controls")
            case .status, .start: return nil // Read-only, or already confirmed by startRecording.
            }
        default: return nil // Shelf actions bind consent to the resolved entry in NoteShelf.
        }
    }

    private func runAsync(_ body: @escaping @MainActor (LocalCommandRouter) async throws -> String,
                          onError: (() -> Void)? = nil,
                          then: (@MainActor (LocalCommandRouter, Int) -> Void)? = nil) {
        stage = .running
        generation += 1
        let token = generation
        let rawRequest = currentRawRequest
        currentTask = Task { [weak self] in
            guard let self, self.isCurrent(token) else { return }
            do {
                let message = try await body(self)
                guard self.isCurrent(token) else { return }
                then?(self, token)
                self.stage = .idle
                self.feedback(message, false)
                self.finishTrace(.done)
            } catch {
                guard self.isCurrent(token) else { return }
                self.stage = .idle
                onError?()
                if error is CancellationError {
                    self.feedback(L10n.tr("local_change.cancelled"), false)
                    self.finishTrace(.stopped)
                    return
                }
                if let missing = error as? PermissionMissingError {
                    if let onMissingPermission = self.onMissingPermission {
                        onMissingPermission(missing.requirement, rawRequest)
                    } else {
                        self.feedback(Self.describe(error), true)
                    }
                    self.finishTrace(.stopped)
                    return
                }
                self.feedback(Self.describe(error), true)
                self.finishTrace(.error)
            }
        }
    }

    private func finishTrace(_ outcome: PerfTrace.Outcome) {
        perf.finish(trace, outcome)
        trace = nil
    }

    // MARK: Rules and texts

    /// Screen Studio said the start did not happen and nothing records because of it. `CancellationError` once it was
    /// sent, no answer, a connection that broke in flight or a reply that can't be read leave the outcome unknown;
    /// `.invalidState` (already recording or paused) and `.busy` (an earlier call still running) may mean a recording
    /// goes on. In all of these the recording mark (and the screen protection it brings) stays.
    static func isConfirmedFailure(_ error: Error) -> Bool {
        guard let error = error as? ScreenStudioError else { return false }
        switch error {
        case .notInstalled, .appNotRunning, .mcpUnavailable, .launchFailed, .permissionNeeded,
             .sessionExpired, .toolFailed, .toolNotAllowed, .invalidArea:
            return true
        default: // .noResponse, .interrupted, .protocolFailure, .invalidState, .busy and any later case: the mark stays.
            return false
        }
    }

    /// Why `command` can't run while the agent works, or nil when it can.
    private static func refusalDuringAgent(_ command: LocalCommand) -> String? {
        switch command {
        case .glide(.selectModel), .glide(.effort):
            return L10n.tr("local_cmd.refusal.model_effort")
        case .glide(.newConversation):
            return Messages.busyNewConversation
        case .settings:
            return L10n.tr("local_cmd.refusal.settings")
        case .glide(.clarifyNote), .glide(.clarifyShelfTransfer), .glide(.clarifyShelfPaste),
             .glide(.clarifyPasteSource), .glide(.note(.save)):
            return nil
        case .glide(.note(.show)), .glide(.note(.copyLatest)), .glide(.note(.select)), .glide(.note(.copyEntry)):
            return L10n.tr("local_cmd.refusal.notes")
        case .glide(.note(.paste)):
            return L10n.tr("local_cmd.refusal.paste")
        case .glide(.openT3), .glide(.draftT3), .glide(.note(.draftT3)):
            return L10n.tr("local_cmd.refusal.t3")
        case .screenStudio(.start):
            return L10n.tr("local_cmd.refusal.ss_start")
        case .screenStudio(.finish), .screenStudio(.openControls):
            return L10n.tr("local_cmd.refusal.ss_window")
        case .help, .glide(.hideBar), .glide(.clearDrawings), .glide(.conversation), .glide(.standby),
             .screenStudio(.pause), .screenStudio(.resume), .screenStudio(.marker), .screenStudio(.status):
            return nil
        }
    }

    static func effortLabel(_ level: String) -> String {
        switch level {
        case "low": return L10n.tr("local_cmd.effort.low")
        case "medium": return L10n.tr("local_cmd.effort.medium")
        case "high": return L10n.tr("local_cmd.effort.high")
        case "xhigh": return L10n.tr("local_cmd.effort.xhigh")
        case "max": return L10n.tr("local_cmd.effort.max")
        default: return level
        }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    enum Messages {
        static var startConfirmation: String { L10n.tr("local_cmd.msg.start_confirmation") }
        static var busy: String { L10n.tr("local_cmd.msg.busy") }
        static var busyFreeText: String { L10n.tr("local_cmd.msg.busy_free_text") }
        static var busyConfirming: String { L10n.tr("local_cmd.msg.busy_confirming") }
        static var cancelled: String { L10n.tr("local_cmd.msg.cancelled") }
        /// Stop ended a command already sent: what already happened stays.
        static var stopped: String { L10n.tr("local_cmd.msg.stopped") }
        static var busyNewConversation: String { L10n.tr("local_cmd.msg.busy_new_conversation") }
        static var help: String { L10n.tr("local_cmd.msg.help") }

        /// The phrases that paste what an incomplete command may have meant, with its number, or 1 when it had none.
        /// The short form pastes into the current draft, so a command for a new thread gets the full one.
        static func shelfPasteHelp(scope: NoteCommand.PositionScope?, position: Int?, newThread: Bool = false) -> String {
            let number = String(position ?? 1)
            guard let scope else {
                return newThread
                    ? L10n.format("notes.paste_help.any_new_thread", number)
                    : L10n.format("notes.paste_help.any", number, number, number)
            }
            let phrase = newThread
                ? L10n.format("notes.phrase.paste_new_thread", scope.spokenNoun, number)
                : L10n.format("notes.phrase.paste", scope.spokenNoun, number)
            return L10n.format("notes.paste_help.one", phrase)
        }
    }
}
