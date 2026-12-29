import Foundation
import os

private let agentLog = Logger(subsystem: "app.hyperglide", category: "agent")

/// The agent loop: observe the screen → send it to Claude → run each streamed command the moment its
/// line arrives → observe again, until the model writes `done` (or answers, or the user stops it).
///
/// Everything runs on the main actor. Asynchronous steps (observing, draining the executor, waiting
/// for a confirmation, settling) are tagged with a task *generation*; `stop`, steering and errors bump
/// it, so work belonging to an older task can never act on a newer one.
@MainActor
public final class AgentController: ActionExecutorDelegate {

    /// Every change is reported to `ui.agentPhaseChanged` and `onPhaseChange`.
    public internal(set) var phase: AgentPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            if oldValue.isBusy, !phase.isBusy, agentTaskIsOver, limitAwaitingDate == nil {
                replaceConversation()
            }
            ui.agentPhaseChanged(phase)
            onPhaseChange?(phase)
        }
    }

    public var onPhaseChange: ((AgentPhase) -> Void)?
    public private(set) var lastMetrics: TurnMetrics?

    let session: ClaudeSessioning
    let perception: Perceiving
    let executor: ActionExecuting
    let ui: AgentUI
    let settings: @MainActor () -> AgentSettings

    // MARK: Task state

    /// Whose task the loop works on, or worked on last.
    var taskKind = TaskKind.own {
        // Here, so that no way of starting a conversation, a successor's included, can keep the words of another kind of task.
        didSet { parser = StreamingActionParser(inAgentTask: isAgentTask) }
    }
    /// The last task from an agent, running or ended.
    public internal(set) var agentTask: AgentTask?
    public var onAgentTaskEnd: ((AgentTask) -> Void)?
    public var agentTaskMayControl: () -> Bool = { true }
    var generation = 0
    var stepCount = 0
    var formatRetries = 0
    /// Progress tracking within a task: the screen the last commands acted on, those commands, and how many
    /// batches in a row repeated the previous one without changing the screen.
    var lastScreenFingerprint: Int?
    var lastBatch: [Action] = []
    var pendingBatch: [Action] = []
    var repeatStreak = 0
    /// The task's first message, until it has been sent (a steer before then folds into it).
    var unsentTaskInstruction: String?
    /// Ordered instructions of the running task (original prompt followed by every steer), kept so the bar can
    /// preserve all of them line-by-line when a missing permission stops the task.
    var currentTaskInstructions: [String] = []
    var pendingSteer: String?
    /// A steer is waiting for the interrupted turn's `result` before it is sent.
    var steerAwaitsInterruptedResult = false
    var steerTimeoutTask: Task<Void, Never>?
    var phaseBeforeConfirm: AgentPhase?
    /// Tracks the active action confirmation so `executorDidDismissConfirmation()` can invalidate it without calling `stop()`.
    private var nextConfirmationID: UInt64 = 0
    private var activeConfirmationID: UInt64?
    private var dismissedConfirmationID: UInt64?
    /// An off-main lookup for the CLI (login shell) is running.
    var resolvingCLI = false
    /// The task's first message waits for that lookup.
    var taskAwaitsCLI = false
    /// The screen the live turn's commands refer to (for the risk gate; no screenshot kept).
    var screenForGate: ScreenObservation?
    /// The first command of the live turn that failed or was refused before it ran, and why. The rest of
    /// the batch is dropped (by the executor, see `BatchDrop`, or here for refused lines), and a `done`
    /// in that turn doesn't count. Reset when the next message goes out.
    var batchFailure: (command: String, error: String)?
    /// Turns in a row that had a failure and made no progress (the same failure as the turn before, or a
    /// screen that didn't change); the task stops at `maxFailedTurns`.
    var consecutiveFailedTurns = 0
    /// The failure of the last turn that had one, to tell a repeat from a new problem.
    var lastFailure: (command: String, error: String)?
    /// The failure of the batch whose continuation is being prepared; judged once its screen is read.
    var drainedFailure: (command: String, error: String)?
    /// The look (and settle) after a batch, a done check, or the first look of a task or steer. Cancelled
    /// whenever the task is abandoned, so its in-flight walk frees the perception queue for the next look.
    var lookTask: Task<Void, Never>?
    /// How often a `done` was refused in this task (see `DoneCheck`); a second refusal ends the task.
    var doneRefusals = 0
    /// In a task from an agent: the last failed step, until a later one works. A `done` in between is asked about once.
    var failedStep: (command: String, error: String)?
    var askedAboutFailedStep = false
    /// How often the model asked for a screenshot and got none. In the user's own task only when the app is kept out of pictures.
    var missingScreenshots = 0
    /// In a task from an agent: a picture was sent, and the model turned out not to read any.
    var modelReadsNoPictures = false
    /// The last instant scroll, so "again" can repeat it.
    var lastInstantScroll: (at: Date, dy: Int)?
    /// The full element list the model last saw, so later screens can go out as change lists.
    var screenLists = ScreenListMemory()
    /// The next screen goes out with its full element list (after the user took over).
    var nextScreenInFull = false

    // MARK: CLI turn bookkeeping
    //
    // The CLI handles messages strictly in order, so stream events always belong to the oldest turn
    // that has no `result` yet. Interrupted turns stay counted until their result arrives; while the
    // oldest outstanding turn is an ignored one, every stream event is dropped.

    var outstandingTurns = 0
    var ignoredTurns = 0
    /// A turn whose output we act on is running.
    var turnInFlight: Bool { outstandingTurns > ignoredTurns }
    /// Stream events currently belong to the live turn.
    var acceptingStream: Bool { outstandingTurns > 0 && ignoredTurns == 0 }
    /// What the live turn writes still counts. Once an agent's task is settled its words and commands don't, only its result.
    private var takesOutput: Bool { acceptingStream && !agentTaskIsOver }

    var parser = StreamingActionParser()
    var turn = TurnState()
    /// The `say` line being written, and whether its text is on show.
    var openSay = (text: "", isShown: false)
    /// A `say` shown while it was written hasn't run yet (`executorDidSay`).
    var saidEarly = false

    // MARK: Conversation state

    var conversationTurns = 0
    /// Size of the conversation after the latest turn, from the CLI's usage report (0 if unknown).
    var contextTokens = 0
    /// The last task stopped at the step limit, so the next one is probably "keep going".
    var lastTaskHitStepLimit = false
    var lastActivity: Date?
    /// Launch-relevant settings changed while busy; restart before the next task.
    var needsRestart = false
    /// The settings the current CLI process was launched with (nil if unknown).
    var launchSettings: AgentSettings?
    /// The user's words in the newest message handed to the session: if it refuses them because the account changed,
    /// the user gets the text back. They are never sent to the new account by themselves.
    var returnableInstruction: String?
    /// The connection there was when the task started, the one its instruction was meant for.
    var taskConnection: ConnectionIdentity?
    /// What the UI still shows of the conversation was said on `connection`; nil once there is nothing. `isForeign`: that
    /// account is gone, or its process is and nothing proves whose the next one will be, whatever the identity says.
    var shown: (connection: ConnectionIdentity?, isForeign: Bool)?
    /// The last task's instruction, when it ended with an error before that was sent, and the connection it was meant
    /// for. `isProven`: a later change of account would be noticed. `mayReturn`: they haven't been given back yet and
    /// weren't seen meant for an account that is gone; they come back to the user at most once (`mayRepeatWhatIsShown`).
    var lastUnsent: (text: String, connection: ConnectionIdentity?, isProven: Bool, mayReturn: Bool)?
    /// How often the session's process ended by itself.
    var processLosses = 0
    /// The executor still holds the last batch's results for "keep going" (the step limit).
    var keepsFeedback = false
    /// The commands of a request that needed no model are running: the model's connection has no part in it.
    var runsInstantly = false

    // MARK: Plan-limit handover state & hooks

    /// Active substitution (for the command bar pill, model card, and Shelf disabling).
    public internal(set) var activeSubstitution: HandoverSubstitution?
    /// Policy returning mode (`ask`/`auto`/`stop`) and optional successor for a rate-limited provider.
    /// Defaults to `.none` (`ask`, no successor), preserving existing behavior until settings UI configures one.
    public var handoverPolicy: @MainActor (LimitedProvider) -> HandoverPolicy = { _ in .none }
    /// Reads the current verified identity (connection + account mark) of a candidate successor synchronously.
    public var handoverSuccessorIdentity: @MainActor (HandoverSuccessor) -> HandoverIdentity? = { _ in nil }
    /// Runs the successor's readiness check (same rule as manual selection, without activating the model).
    public var handoverCheckReadiness: @MainActor (HandoverSuccessor) async throws -> String? = { _ in nil }
    /// True when another feature (such as an Astra clip) currently holds `providerID`'s connection.
    public var handoverIsConnectionBusyElsewhere: @MainActor (String) -> Bool = { _ in false }
    /// Updates the single source of truth for the active agent model in memory (never mutates `settings.model`).
    public var onHandoverModelOverrideChanged: @MainActor (String?) -> Void = { _ in }
    /// Returns the user's configured model ID in Settings (distinct from the temporary substitute).
    public var handoverConfiguredModelID: @MainActor () -> String? = { nil }
    /// Optional check for whether the successor's settings and capabilities allow sending screenshots.
    public var handoverSuccessorAllowsScreenshots: (@MainActor (HandoverSuccessor) -> Bool)?
    /// Reads the non-secret account mark of a limited primary provider (Claude / Codex) to invalidate its limit on account switch.
    public var handoverPrimaryAccountMark: @MainActor (LimitedProvider) -> HandoverAccountMark? = { _ in nil }
    /// True while a quick model selection check (`checkingModelID`) is running, blocking new tasks even under handover consent.
    public var handoverIsModelSelectionInProgress: @MainActor () -> Bool = { false }

    public var now: @Sendable () -> Date = { Date() } {
        didSet {
            handoverStore = AgentHandoverStore(now: now)
        }
    }
    var handoverStore = AgentHandoverStore()
    var handoverLastPrimaryReasons: [LimitedProvider: String] = [:]
    var handoverState: HandoverPhaseState = .idle
    var pausedHandover: PausedHandover?
    var handoverUnsentAdditions: [String] = []
    /// The provider whose limit ended an agent's task at the first sign: the result of that turn still brings the date.
    var limitAwaitingDate: LimitedProvider?
    var activeHandoverModelOverride: String?
    var handoverFreezeTask: Task<Void, Never>?
    var handoverFlowTask: Task<Void, Never>?
    var handoverCardTimeout: Duration = .seconds(60)
    var handoverReadinessTimeout: Duration = .seconds(20)
    var sleepForHandover: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// The connection a running task was started with; its key and address must not change until it ends.
    public var connectionInUse: ConnectionIdentity? { phase.isBusy ? launchSettings?.connection : nil }

    static let staleConversationInterval: TimeInterval = 15 * 60
    /// Every turn re-reads the whole conversation (a full <screen> per turn), so a long one slows
    /// down the first token. A new task starts a fresh conversation past these limits.
    static let maxConversationTurns = 20
    static let maxConversationTokens = 50_000
    /// Even "keep going" after the step limit starts afresh past this, well before the context
    /// window fills up and the CLI has to compact it.
    static let hardConversationTokens = 150_000
    /// How long a steer waits for the interrupted turn's `result` before it is sent anyway.
    var steerResultTimeout: Duration = .milliseconds(1500)
    /// How long a `done` check waits for the screen to show the last command's effect, and how often it looks.
    /// Both count from the end of the batch, first look (`settleDelayMs`) included: the check is the settle.
    var doneCheckTimeout: Duration = .milliseconds(1500)
    var doneCheckInterval: Duration = .milliseconds(150)
    /// When the first look after a batch still shows the screen the batch acted on, look again after these
    /// waits (the last repeats) until it changes, then until two looks match, within the cap (see `SettleTracker`).
    var settleRechecks: [Duration] = [.milliseconds(150), .milliseconds(250), .milliseconds(500)]
    var settleQuiet: Duration = .milliseconds(100)
    var settleCap: Duration = .milliseconds(1000)
    /// An app being opened or brought to the front can take longer.
    var settleCapAfterOpen: Duration = .milliseconds(1500)
    static let maxFailedTurns = 3
    /// Past this conversation size every screen goes out in full: a CLI may compact the conversation as it
    /// nears its context window, and a change list must never build on a full list that was summarized away.
    static let changeListTokenLimit = 100_000
    /// The bundle id of the app that would get an instant command's keys: nil when unknown or when
    /// Glide itself is in front, so app-specific shortcuts go to the model. The app sets it.
    public var frontmostBundleID: @MainActor () -> String? = { nil }
    /// Whether Glide itself is the frontmost app (after Settings, say): instant key shortcuts would land
    /// in its own windows, so those requests go to the model. The app sets it.
    public var frontmostIsSelf: @MainActor () -> Bool = { false }
    /// The reasoning level the selected model really runs with, for `perf` (Codex models have their own). nil: the
    /// settings' effort. The app sets it.
    public var effectiveEffort: @MainActor () -> String? = { nil }
    /// Whether the model may be used now, besides an activated AI; synchronous, no I/O. Asked after local and instant
    /// commands, again right before a task's first message, and before any process is launched (prewarm, a new
    /// conversation, a settings change). A running task is not asked again. The app sets it, e.g. while the account of
    /// a model picked a moment ago is still being checked.
    public var mayStartAI: @MainActor (AgentSettings) -> Bool = { _ in true }
    /// Whether an agent's task may have pictures of its app. Asked before and after every look, because the user can change it
    /// during the task. The app sets it.
    public var agentTaskAllowsScreenshots: @MainActor (TaskApp) -> Bool = { _ in true }
    /// The selected process and how many times it left the front. Waits only for the one permitted return.
    public var agentTaskView: (@MainActor () async -> (pid: Int32, revision: Int)?)?

    /// The same for the user's own task, asked about the screen just read: whether pictures show the app in front. The app sets it.
    public var ownTaskAllowsScreenshots: @MainActor (ScreenObservation) -> Bool = { _ in true }
    /// Grows when the user keeps another app out of pictures, or no longer does. What was seen under an earlier version isn't
    /// sent. The app sets it.
    public var screenshotRulesVersion: @MainActor () -> UInt64 = { 0 }
    /// Times each request. Tests replace it.
    var perf: PerfTrace = .shared
    /// Finds the CLI off the main thread, login shell included, so the session's next launch finds
    /// it in the cache (`ClaudeCLI.makeLaunchConfig` never asks a login shell on the main thread).
    /// Returns whether it was found. Tests replace it.
    var locateCLI: @MainActor (AgentSettings) async -> Bool = { await ClaudeCLI.resolve(override: $0.claudePath) != nil }

    static let takeoverFeedback = "The user took over the mouse and keyboard: your commands that hadn't run yet were dropped, "
        + "and the screen may have changed. Check it before you continue."

    public init(session: ClaudeSessioning, perception: Perceiving, executor: ActionExecuting, ui: AgentUI,
                settings: @escaping @MainActor () -> AgentSettings) {
        self.session = session
        self.perception = perception
        self.executor = executor
        self.ui = ui
        self.settings = settings
        executor.delegate = self
        session.eventHandler = { [weak self] event in self?.handle(event) }
        session.terminationHandler = { [weak self] _ in self?.sessionTerminated() }
    }

    // MARK: Public API

    /// Spawns the CLI ahead of the first task (costs no tokens).
    public func prewarm() {
        // Never under a running task or active handover/pause: one whose process just died must not go on in a new one.
        guard !phase.isBusy, pausedHandover == nil, isHandoverTransitionIdle else { return }
        // Also with a running session: once the limit is over, the bar names the user's own model again.
        reconcileSubstitutionWhenIdle(keepUntilResetOverride: true)
        guard !session.isRunning, modelMayStart(settings()) else { return }
        do {
            try startPrewarmed()
        } catch ClaudeSessionError.cliNotFound {
            // Not at a usual install location. A login shell may know it, but never on the main thread.
            resolveCLIInBackground()
        } catch {
            agentLog.info("Prewarm failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startPrewarmed() throws {
        shown?.isForeign = true // Said to a process that is gone; the new one can't tell any more.
        try session.start()
        resetConversation()
        launchSettings = settings()
        needsRestart = false
    }

    /// A new task when idle; otherwise steers the running task toward the new instruction.
    public func submit(_ instruction: String, source: InputSource) {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        endAgentTask(.userActive) // The user's own words never steer an agent's task: it ends, and theirs is a new one.
        if handleSubmitDuringHandover(text, source: source) { return }
        perf.agentAccepted(voice: source == .voice, characters: text.count)
        if phase.isBusy {
            steer(text)
        } else {
            startTask(text)
        }
    }

    public func stop() {
        stop(emitDeclinedForOpenCard: true, returnUnsentHandover: true)
    }

    func stop(emitDeclinedForOpenCard: Bool, returnUnsentHandover: Bool = true) {
        // Whoever stops an agent's task for another reason has settled it before.
        settleAgentTask(.because(.userActive))
        let unsentHandover = returnUnsentHandover ? collectUnsentHandoverInstruction() : nil
        if emitDeclinedForOpenCard, case let .awaitingDecision(pending) = handoverState, !pending.isAutomatic {
            ui.agentHandoverStatus(.declined(successor: pending.successor, reason: .user))
        }
        generation += 1
        abortHandoverTransition(keepUntilResetOverride: true)
        cancelLook()
        dropSayPreview()
        releaseExecutor()
        batchFailure = nil
        clearSteer()
        unsentTaskInstruction = nil
        currentTaskInstructions = []
        returnableInstruction = nil
        taskAwaitsCLI = false
        phaseBeforeConfirm = nil
        if turnInFlight {
            ignoredTurns += 1
            // A turn that hit the plan limit is over: it only still reads the date, which an interrupt would lose.
            if limitAwaitingDate == nil { session.interrupt() }
        }
        phase = .idle
        ui.agentActivity(nil)
        if let unsentHandover {
            ui.agentInstructionNotSent(unsentHandover)
        }
        perf.finishAgent(.stopped)
    }

    /// Stops and continues with a fresh CLI process (pre-warmed when possible), or none while the model may not start.
    public func newConversation() {
        let wasAgent = isAgentTask && phase.isBusy
        stop()
        if !wasAgent || limitAwaitingDate != nil { replaceConversation() }
    }

    private func replaceConversation() {
        if agentTaskIsOver {
            returnableInstruction = nil
            screenForGate = nil
            turn = TurnState()
            parser.reset()
            resetProgressTracking()
        }
        var restarted = false
        if modelMayStart(settings()) {
            do {
                try session.restart(config: nil)
                launchSettings = settings()
                restarted = true
            } catch {
                agentLog.info("Restart failed")
            }
        }
        if !restarted {
            // Never keep the old conversation alive by accident; the next task launches anew.
            session.shutdown()
            launchSettings = nil
        }
        resetConversation()
        needsRestart = false
        shown = nil
    }

    /// The user grabbed the mouse/keyboard. Everything queued or still streaming was planned for the
    /// screen as it was, so (as with a steer) it is dropped, the live turn is interrupted, and the task
    /// carries on from a fresh look at the screen in `userResumed()`.
    /// Ignored while confirming (the user is answering the prompt) or when not busy.
    ///
    /// A task from an agent ends instead: nobody is there to give the Mac back to it.
    public func userTookOver() {
        guard !isAgentTask else { return endAgentTask(.userActive) }
        guard phase.isBusy, phase != .paused, phase != .confirming else { return }
        generation += 1
        let handoverPause = pauseHandoverIfNeeded()
        cancelLook()
        dropSayPreview()
        executor.cancelAll()
        if executor.isFrozen { executor.unfreeze() }
        executor.isPaused = true
        batchFailure = nil
        drainedFailure = nil
        if turnInFlight && !handoverPause.preserveInFlightTurn {
            ignoredTurns += 1
            session.interrupt()
        }
        // A steer waiting for its interrupted turn goes out on resume instead, with a fresh look.
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
        // The interrupted turn may not have been kept whole: the screen after the takeover goes out in full.
        nextScreenInFull = true
        phase = .paused
    }

    /// The user let go: look at the screen again and continue from there.
    public func userResumed() {
        guard phase == .paused else { return }
        executor.isPaused = false
        if executor.isFrozen { executor.unfreeze() }
        if resumePausedHandoverIfNeeded() {
            return
        }
        guard !runsInstantly else {
            finishTask(as: .done) // Its commands were dropped, and the model's conversation is about something else.
            return
        }
        guard !taskAwaitsCLI else {
            phase = .starting // The first message goes out once the CLI is found.
            return
        }
        let gen = generation
        let outgoing: Outgoing
        if unsentTaskInstruction != nil {
            outgoing = .task
        } else if pendingSteer != nil {
            outgoing = .steer
        } else {
            outgoing = .continuation(extraFeedback: [Self.takeoverFeedback])
        }
        phase = session.isRunning ? .thinking : .starting
        lookTask = Task { [weak self] in await self?.observeAndSend(outgoing, wantScreenshot: false, generation: gen) }
    }

    /// Applies new settings: restarts the CLI right away when idle, or before the next task when busy.
    /// Settings that don't affect the CLI process (steps, screenshots…) take effect on the next turn
    /// without dropping the conversation.
    public func settingsChanged() {
        reconcileSubstitutionAfterSettingsChange()
        let current = settings()
        if let launched = launchSettings, Self.sameLaunchSettings(launched, current) {
            needsRestart = false
            return
        }
        if phase.isBusy {
            needsRestart = true
            return
        }
        needsRestart = false
        guard session.isRunning else { return } // The next start() reads the new configuration.
        // The new conversation can't tell any more that the account changed during this one.
        if session.accountMayHaveChanged {
            shown?.isForeign = true
            lastUnsent?.isProven = false
            if session.accountHasChanged { lastUnsent?.mayReturn = false } // Seen meant for an account that is gone.
        }
        guard modelMayStart(current) else {
            needsRestart = true // Nothing is launched for a model that may not start; the next task restarts.
            return
        }
        do {
            try session.restart(config: nil)
            launchSettings = current
        } catch {
            session.shutdown()
            launchSettings = nil
            agentLog.info("Restart after settings change failed: \(error.localizedDescription, privacy: .public)")
        }
        resetConversation()
    }

    // MARK: ActionExecutorDelegate

    public func executorWillPerform(_ action: Action, description: String) {
        // The last moment before the effect, after any wait: unknown effects are always blocked.
        guard !refuseIfBlocked(action) else { return } // That cancelled the queue, this action included.
        guard !stopIfConnectionChanged() else { return }
        if isAgentTask { agentTask?.willDo(action, on: screenForGate) }
        ui.agentActivity(description)
    }

    public func executorDidFail(_ action: Action, error: String) {
        if ConsentGuard.isConsentStop(error) {
            refuseBlockedAction(action, error: error)
            return
        }
        instantRunFailed = true
        // The executor drops the rest of the batch; the model hears about it through
        // `executor.takeFeedback()` in the next <screen>, and this turn's `done` doesn't count.
        if BatchDrop.failureDropsRest(action) {
            if batchFailure == nil { batchFailure = (action.shortDescription, error) }
            noteFailedStep(action.shortDescription, error)
        }
        let what = action.uiDescriptionWithoutText
        ui.agentActivity(L10n.format("agent.activity.failed", what.prefix(1).lowercased() + what.dropFirst(), error))
    }

    public func executorNeedsConfirmation(_ message: String) async -> Bool {
        await executorNeedsConfirmation(message, answer: .plain, prompt: nil, source: .app)
    }

    public func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool {
        await executorNeedsConfirmation(message, answer: answer, prompt: nil, source: .app)
    }

    public func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
        await executorNeedsConfirmation(message, answer: answer, prompt: prompt, source: .app)
    }

    public func executorDidDismissConfirmation() {
        dismissedConfirmationID = activeConfirmationID
        if phase == .confirming {
            phase = phaseBeforeConfirm ?? .acting
            phaseBeforeConfirm = nil
        }
        ui.agentDismissConfirmation()
    }

    public func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
        guard phase.isBusy else { return false } // The task ended as the question came up.
        // Unknown effects are always blocked, before and after waiting for the user's answer.
        guard !refuseIfBlocked(.confirm(message)) else { return false }
        guard !isAgentTask else {
            // Nobody is at the Mac to answer: the step is the user's, and the task ends before it. The executor has put it into words.
            let settled = settleAgentTask(.because(.confirmation), words: message)
            stop()
            if let step = settled?.yourStep { ui.agentSaid(step) }
            return false
        }
        let gen = generation
        nextConfirmationID &+= 1
        let confirmationID = nextConfirmationID
        activeConfirmationID = confirmationID
        if phase != .confirming { phaseBeforeConfirm = phase }
        phase = .confirming
        let approved = await ui.agentConfirm(message, answer: answer, prompt: prompt, source: source)
        if activeConfirmationID == confirmationID { activeConfirmationID = nil }
        // `freeze()` dismissed this question before handover: return false without calling `stop()` or clearing `stepLog`.
        if dismissedConfirmationID == confirmationID {
            dismissedConfirmationID = nil
            phaseBeforeConfirm = nil
            return false
        }
        guard gen == generation else { return false }
        let restored = phaseBeforeConfirm ?? .acting
        phaseBeforeConfirm = nil
        guard approved else {
            // Ends the task now, even if the model is still streaming more commands.
            stop()
            ui.agentSaid(L10n.tr("agent.confirm.stopped"))
            return false
        }
        guard !refuseIfBlocked(.confirm(message)) else { return false }
        // The answer was about a step the earlier account's model asked for.
        guard !stopIfConnectionChanged() else { return false }
        phase = restored
        return true
    }

    public func executorDidRequirePermission(_ requirement: PermissionRequirement) {
        stopForMissingPermission(requirement)
    }

    func stopForMissingPermission(_ requirement: PermissionRequirement) {
        guard !isAgentTask else {
            // No card on a Mac nobody is at, and the agent's words don't go into the user's bar.
            switch requirement {
            case .screenRecording: settleAgentTask(.because(.screenUnreadable))
            case .accessibility(nil): settleAgentTask(.because(.accessEnded))
            case .accessibility: settleAgentTask(.because(.appDenied))
            }
            stop()
            return
        }
        let lines = currentTaskInstructions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let instruction: String? = if !lines.isEmpty {
            lines.joined(separator: "\n")
        } else {
            unsentTaskInstruction ?? pendingSteer
        }
        instantRunFailed = false
        stop(emitDeclinedForOpenCard: false, returnUnsentHandover: false)
        ui.agentMissingPermission(requirement, instruction: instruction)
    }

    public func executorDidRecordStep(_ record: ActionStepRecord) {
        if isAgentTask { agentTask?.didDo(record) }
    }

    public func executorDidSay(_ text: String) {
        guard phase.isBusy else { return } // The task ended just before the reply's turn came.
        saidEarly = false
        if isAgentTask { agentTask?.hear(text) }
        ui.agentSaid(text)
        perf.mark(.firstVisibleSay)
    }

    // MARK: Starting and steering

    /// Set when an action fails during an instant command, so the task falls back to the model.
    private var instantRunFailed = false

    /// Runs a request the instant-command grammar understood, without a model turn. If any command fails
    /// (an app name that isn't installed, say), the request goes to the model with that feedback.
    private func runInstant(_ actions: [Action], instruction: String) {
        perf.agentRunsInstantly()
        generation += 1
        cancelLook()
        let gen = generation
        resetProgressTracking()
        clearSteer()
        phaseBeforeConfirm = nil
        executor.isPaused = false
        if executor.isFrozen { executor.unfreeze() }
        instantRunFailed = false
        runsInstantly = true
        executor.resetStepLog()
        currentTaskInstructions = [instruction]
        // Ends any dropping left from a task that ended on a failure, so these commands run. From here on the
        // feedback is about this request alone: if a command fails, that is all the model hears of it.
        _ = executor.takeFeedback()
        keepsFeedback = false
        ui.agentTaskStarted(instruction)
        phase = .acting
        var openedApp: String?
        for action in actions {
            if let question = RiskGate.question(for: action, screen: screenForGate, openedApp: openedApp) {
                executor.enqueue(.confirm(question))
            }
            if case let .open(target) = action {
                openedApp = target
            }
            executor.enqueueInstant(action)
        }
        // "again" repeats a scroll, and nothing else.
        let scrollLines: Int? = actions.allSatisfy({ if case .scroll = $0 { return true } else { return false } })
            ? actions.last.flatMap { if case let .scroll(_, _, dy) = $0 { return dy } else { return nil } } : nil
        let connection = settings().connection
        let accountHadChanged = session.accountHasChanged
        let losses = processLosses
        Task { [weak self, executor] in
            await executor.drain()
            guard let self, gen == self.generation else { return }
            if self.instantRunFailed, actions.contains(where: { $0.effectDecision.isBlocked }) {
                // Unknown effects never fall back to the model.
                self.refuseBlockedAction()
            } else if self.instantRunFailed,
               !ConnectionIdentity.continues(connection, self.settings().connection)
                || (self.session.accountHasChanged && !accountHadChanged) || self.processLosses != losses {
                // The request was made for the connection there was then: the user decides about this one.
                self.unsentTaskInstruction = instruction
                self.endTaskAfterConnectionChange()
            } else if self.instantRunFailed {
                agentLog.info("Instant command failed; asking the model")
                // The failure (and anything it made the executor skip) reaches the model as feedback.
                self.startTask(instruction, allowInstant: false)
            } else {
                _ = executor.takeFeedback()
                self.lastInstantScroll = scrollLines.map { (Date(), $0) }
                self.finishTask(as: .done)
            }
        }
    }

    /// A task from an agent comes through `startAgentTask`, which has already told the executor.
    func startTask(_ instruction: String, allowInstant: Bool = true, kind: TaskKind = .own) {
        if limitAwaitingDate != nil { // The next task doesn't wait for that date.
            limitAwaitingDate = nil
            session.interrupt()
            replaceConversation()
        }
        taskKind = kind
        if kind == .own { _ = executor.begin(.own) }
        if allowInstant, settings().instantCommands {
            let parse = perf.begin(.instantParse)
            let actions = InstantCommands.actions(for: instruction, frontmostBundleID: frontmostBundleID(),
                                                  frontIsSelf: frontmostIsSelf(), lastScroll: lastInstantScroll,
                                                  tolerant: true)
            perf.end(parse)
            if let actions {
                if actions.contains(where: { $0.effectDecision.isBlocked }) {
                    // Unknown effects are refused whole, before anything runs, and never handed to the model instead.
                    ui.agentTaskStarted(instruction)
                    refuseBlockedAction()
                    return
                }
                runInstant(actions, instruction: instruction)
                return
            }
        }
        lastInstantScroll = nil // "again" after a model task is not about the old scroll.
        runsInstantly = false
        if executor.isFrozen { executor.unfreeze() }
        // Check common start gates (`aiActivated` and in-progress model selection) BEFORE handover interception.
        guard settings().aiActivated, !handoverIsModelSelectionInProgress() else {
            refuseModelRequest(instruction)
            return
        }
        let substituteForTask: ActiveTaskHandover?
        switch isAgentTask ? .continueNormalTask : interceptNewTaskForPlanLimit(instruction, isInstantFallback: !allowInstant) {
        case .handled:
            return
        case let .continueNormalTaskOnSubstitute(active):
            substituteForTask = active
        case .continueNormalTask:
            substituteForTask = nil
        }
        let current = settings()
        guard modelMayStart(current) else {
            refuseModelRequest(instruction)
            return
        }
        generation += 1
        cancelLook()
        let gen = generation
        stepCount = 0
        formatRetries = 0
        resetProgressTracking()
        clearSteer()
        phaseBeforeConfirm = nil
        taskAwaitsCLI = false
        executor.isPaused = false
        if allowInstant { executor.resetStepLog() }
        if let substituteForTask {
            handoverState = .runningSuccessor(substituteForTask)
        }
        unsentTaskInstruction = instruction
        currentTaskInstructions = [instruction]
        returnableInstruction = nil
        lastUnsent = nil
        taskConnection = current.connection
        if shownIsForeign(to: current.connection) {
            shown = nil
            ui.agentConnectionChanged(unsent: nil)
        }
        if !isAgentTask { ui.agentTaskStarted(instruction) }

        phase = session.isRunning ? .thinking : .starting
        do {
            try launchForTask(current)
        } catch ClaudeSessionError.cliNotFound {
            // Not at any of the usual install locations. A login shell may know where it is, but that
            // lookup never runs on the main thread: the first message goes out once it's done.
            taskAwaitsCLI = true
            resolveCLIInBackground()
            return
        } catch {
            fail(with: error)
            return
        }
        if turnInFlight {
            // Not expected (a live turn means we were busy), but never mix two turns' output.
            ignoredTurns = outstandingTurns
            session.interrupt()
        }
        lookTask = Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
    }

    /// Launches the CLI for a new task, or restarts it for a fresh conversation when the current one
    /// is stale, too long, may belong to another account, or runs with other launch settings than `current`
    /// (e.g. a model picked just before submitting, before the debounced `settingsChanged()` arrived).
    private func launchForTask(_ current: AgentSettings) throws {
        let wasRunning = session.isRunning
        let stale = lastActivity.map { Date().timeIntervalSince($0) > Self.staleConversationInterval } ?? false
        // Unknown launch settings: nothing says the running conversation was held with this connection.
        let launchedDifferently = launchSettings.map { !Self.sameLaunchSettings($0, current) } ?? true
        if wasRunning && ((isAgentTask && conversationTurns > 0) || needsRestart || stale || launchedDifferently || conversationIsTooLong
                          || session.accountMayHaveChanged) {
            try session.restart(config: nil)
            resetConversation()
        } else {
            if !wasRunning { resetConversation() }
            try session.start()
        }
        needsRestart = false
        launchSettings = current
        lastTaskHitStepLimit = false
        keepsFeedback = false // The same conversation goes on and may hear it; a new one has dropped it.
    }

    // MARK: Unknown effect safety

    /// Ends the attempt if `action` has a blocked (`.unknown`) effect. Without a task under way, it is cancelled
    /// without a word.
    private func refuseIfBlocked(_ action: Action) -> Bool {
        guard action.effectDecision.isBlocked else { return false }
        // No command text in the log: it can carry typed text or a URL.
        agentLog.info("Blocked an action with an unknown effect; ending the attempt")
        if phase.isBusy { refuseBlockedAction() } else { stop() }
        return true
    }

    /// The executor stopped an action, or its effect was unknown before it reached the executor.
    private func refuseBlockedAction(_ action: Action? = nil, error: String = L10n.tr("agent.error.invalid_commands")) {
        let wasAgent = isAgentTask, gen = generation
        let settled: AgentTask?
        if let action {
            settled = settleAgentTask(stoppedAt: action, by: error)
        } else {
            settled = settleAgentTask(.because(.confirmation))
        }
        guard generation == gen else { return }
        instantRunFailed = false
        stop()
        guard wasAgent else { return ui.agentSaid(error) }
        // stop advances once. Its idle callback may already have started another conversation.
        guard generation == gen + 1, let step = settled?.yourStep else { return }
        let warning = ResolvedInterfaceLanguage.allCases.map { L10n.tr("executor.partial_text", language: $0) }
            .first { error.hasSuffix("\n" + $0) }
        ui.agentSaid([warning, step].compactMap { $0 }.joined(separator: "\n"))
    }

    // MARK: A model that may not start

    func modelMayStart(_ current: AgentSettings) -> Bool {
        current.aiActivated && mayStartAI(current)
    }

    /// Nothing of a request was sent because the model may not start. `agentNeedsAISetup` comes before the phase leaves a
    /// request under way, so its end can't read as done; the app keeps the words. What another connection said goes.
    func refuseModelRequest(_ instruction: String) {
        guard !isAgentTask else {
            settleAgentTask(.because(.modelFailed))
            stop()
            return
        }
        if phase.isBusy {
            generation += 1
            cancelLook()
            dropSayPreview()
            executor.cancelAll()
            executor.taskEnded()
            executor.isPaused = false
            clearSteer()
            unsentTaskInstruction = nil
            currentTaskInstructions = []
            returnableInstruction = nil
            taskAwaitsCLI = false
            phaseBeforeConfirm = nil
        }
        abortHandoverTransition(keepUntilResetOverride: true)
        _ = executor.takeFeedback()
        let connection = settings().connection
        if shownIsForeign(to: connection) || unsentIsForeign(to: connection) {
            shown = nil
            lastUnsent = nil
            ui.agentConnectionChanged(unsent: nil)
        }
        ui.agentNeedsAISetup(for: instruction)
        if phase != .idle {
            phase = .idle
            ui.agentActivity(nil)
        }
        perf.finishAgent(.refused)
    }

    // MARK: A connection that changes

    /// Whether what the UI shows was said on another connection than `connection`, or may have been: without the process
    /// it was said to, nothing tells.
    private func shownIsForeign(to connection: ConnectionIdentity?) -> Bool {
        guard let shown else { return false }
        return shown.isForeign || !session.isRunning || session.accountMayHaveChanged
            || !ConnectionIdentity.continues(shown.connection, connection)
    }

    /// The same for an instruction that was never sent to anyone.
    private func unsentIsForeign(to connection: ConnectionIdentity?) -> Bool {
        guard let lastUnsent else { return false }
        return !lastUnsent.isProven || session.accountMayHaveChanged || !ConnectionIdentity.continues(lastUnsent.connection, connection)
    }

    /// Whether `now` is an account told apart from `earlier`'s: not the first one read (0 → 1), another service or key.
    private static func isAnotherAccount(_ earlier: ConnectionIdentity?, _ now: ConnectionIdentity?) -> Bool {
        guard let earlier, let now, earlier.provider == now.provider else { return false }
        return earlier.accountRevision > 0 && earlier.accountRevision != now.accountRevision
    }

    /// Asked before an instruction the UI still shows is sent again as it is ("Try again"). false: it went to, or was
    /// meant for, a connection that is gone or may be. The UI has then been told to drop the conversation; only words
    /// that had never been sent come back (`agentInstructionNotSent`), once, for the user to send on their own, and
    /// never when they were meant for an account known to be another one than there is now. true does not let the
    /// repeat past anything: it goes through `submit`, local and instant commands, and `mayStartAI` like new words.
    public func mayRepeatWhatIsShown() -> Bool {
        guard !phase.isBusy else { return true }
        reconcileSubstitutionWhenIdle(keepUntilResetOverride: true)
        let connection = settings().connection
        guard shownIsForeign(to: connection) || unsentIsForeign(to: connection) else { return true }
        shown = nil
        let unsent = lastUnsent.flatMap {
            $0.mayReturn && !session.accountHasChanged && !Self.isAnotherAccount($0.connection, connection) ? $0.text : nil
        }
        lastUnsent = nil
        ui.agentConnectionChanged(unsent: unsent)
        if let unsent { ui.agentInstructionNotSent(unsent) }
        return false
    }

    /// Whether the running conversation was launched with another connection than there is now. A different service
    /// picked during a task isn't one: the task keeps its own, and the next one uses the new.
    ///
    /// - Parameter beforeSending: something is about to be added to the conversation, which takes more than no sign of
    ///   a change: without any way to tell the account, nothing may follow the first message.
    func connectionHasChanged(beforeSending: Bool) -> Bool {
        guard !runsInstantly, let launched = launchSettings else { return false }
        if beforeSending ? session.accountMayHaveChanged : session.accountHasChanged { return true }
        guard let before = launched.connection, var now = settings().connection else {
            return launched.connection != settings().connection
        }
        guard now.provider == before.provider else { return false }
        // The session knows better: reading an account that can't be identified raises the revision by itself.
        now.accountRevision = before.accountRevision
        return !ConnectionIdentity.continues(before, now)
    }

    /// Ends the running task if its connection changed. Returns whether it did.
    private func stopIfConnectionChanged(beforeSending: Bool = false) -> Bool {
        guard phase.isBusy, connectionHasChanged(beforeSending: beforeSending) else { return false }
        agentLog.info("The task's connection changed; ending the task")
        endTaskAfterConnectionChange()
        return true
    }

    /// The task can't go on: its conversation belongs to a connection that is gone. Drops everything that came from it
    /// (the session's history, replies on their way, commands not run yet, what the UI shows) and gives the user back
    /// the words that were never sent, to send again if they want to.
    ///
    /// - Parameter saysSo: `message` tells the user that the connection changed, so that Try again is their decision
    ///   about the current one. Not when the process just died.
    func endTaskAfterConnectionChange(_ message: String = ConnectionIdentity.changedMessage, refused: String? = nil,
                                      saysSo: Bool = true) {
        let handoverAdditions = takeUnsentHandoverAdditions()
        let unsent: String?
        if isAgentTask {
            unsent = nil // Not the user's words: they are not offered to them again.
        } else if let unsentTask = unsentTaskInstruction {
            unsent = unsentTask
        } else if let base = pendingSteer ?? refused {
            unsent = handoverAdditions.map { "\(base)\n\($0)" } ?? base
        } else {
            unsent = handoverAdditions
        }
        abortHandoverTransition(keepUntilResetOverride: false)
        session.shutdown()
        launchSettings = nil
        needsRestart = false
        shown = nil
        ui.agentConnectionChanged(unsent: unsent)
        endTaskWithError(message)
        resetConversation()
        screenForGate = nil
        lastUnsent = unsent.map { (text: $0, connection: settings().connection, isProven: saysSo, mayReturn: false) }
        if let unsent { ui.agentInstructionNotSent(unsent) }
    }

    /// Checked between tasks, where switching to a fresh (pre-warmed) process costs nothing.
    private var conversationIsTooLong: Bool {
        if lastTaskHitStepLimit {
            // "keep going" needs the history: start over only before the context would overflow.
            return contextTokens > Self.hardConversationTokens
        }
        return conversationTurns > Self.maxConversationTurns || contextTokens > Self.maxConversationTokens
    }

    /// Looks for the CLI off the main thread (the login-shell lookup can take seconds), then launches
    /// it for the waiting task, or as a prewarm.
    private func resolveCLIInBackground() {
        guard !resolvingCLI else { return }
        resolvingCLI = true
        let current = settings()
        Task { [weak self] in
            guard let self else { return }
            let found = await self.locateCLI(current)
            self.resolvingCLI = false
            self.cliResolved(found: found)
        }
    }

    private func cliResolved(found: Bool) {
        guard taskAwaitsCLI else {
            // A prewarm: launch now unless something else already did.
            guard found, !phase.isBusy, !session.isRunning, modelMayStart(settings()) else { return }
            do {
                try startPrewarmed()
            } catch {
                agentLog.info("Prewarm failed: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        taskAwaitsCLI = false
        guard phase.isBusy, let instruction = unsentTaskInstruction else { return }
        let current = settings()
        guard ConnectionIdentity.continues(taskConnection, current.connection) else {
            endTaskAfterConnectionChange() // Another service was picked while the task waited for this one.
            return
        }
        guard modelMayStart(current) else {
            refuseModelRequest(instruction) // Nothing is launched for it either.
            return
        }
        do {
            guard found else { throw ClaudeSessionError.cliNotFound }
            try launchForTask(current)
        } catch {
            fail(with: error)
            return
        }
        guard phase != .paused else { return } // userResumed() sends it.
        let gen = generation
        lookTask = Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
    }

    func resetProgressTracking() {
        lastScreenFingerprint = nil
        lastBatch = []
        pendingBatch = []
        repeatStreak = 0
        batchFailure = nil
        consecutiveFailedTurns = 0
        lastFailure = nil
        drainedFailure = nil
        doneRefusals = 0
        failedStep = nil
        askedAboutFailedStep = false
        missingScreenshots = 0
        modelReadsNoPictures = false
    }

    /// Feedback about progress for the next message, and whether to stop: compares the new screen with the
    /// one the last commands acted on. Only for screens with an element list (a screenshot-only screen
    /// can change without its elements changing).
    func progressNotes(for observation: ScreenObservation, afterBatch batch: [Action]) -> (notes: [String], stop: Bool) {
        let fingerprint = ScreenFingerprint.of(observation)
        defer {
            lastScreenFingerprint = fingerprint
            if !batch.isEmpty { lastBatch = batch }
        }
        guard let fingerprint, let previous = lastScreenFingerprint, !batch.isEmpty, fingerprint == previous else {
            repeatStreak = 0
            return ([], false)
        }
        repeatStreak = batch == lastBatch ? repeatStreak + 1 : 0
        if repeatStreak >= 2 { return ([], true) }
        var notes = ["the screen looks the same as before your last commands: they may not have worked"]
        if repeatStreak == 1 {
            notes.append("you repeated the same commands and nothing changed: don't repeat them; try another way or say what is blocking you")
        }
        return (notes, false)
    }

    /// Counts a failed turn toward `maxFailedTurns` when it made no progress: it failed the same way as the
    /// turn before, or the screen (`observation`, read after it) still matches the one it acted on. A turn
    /// that failed differently and changed the screen resets the count. Returns whether the task should stop.
    private func failedTurnsExhausted(_ failure: (command: String, error: String), observation: ScreenObservation) -> Bool {
        drainedFailure = nil
        let repeated = lastFailure.map { $0.command == failure.command && $0.error == failure.error } ?? false
        // Screens without a fingerprint can't be compared: count them, as a repeat.
        let unchanged = ScreenFingerprint.of(observation).map { $0 == lastScreenFingerprint } ?? true
        lastFailure = failure
        consecutiveFailedTurns = repeated || unchanged ? consecutiveFailedTurns + 1 : 0
        return consecutiveFailedTurns >= Self.maxFailedTurns
    }

    private func steer(_ instruction: String) {
        // Never steer while a handover transition is paused: keep stop words stopping and other words queued for resume.
        guard pausedHandover == nil else {
            if HandoverVoiceCommand.classify(instruction) == .stop {
                stop()
            } else {
                appendWordsDuringHandoverTransition(instruction)
            }
            return
        }
        cancelLook()
        dropSayPreview()
        executor.cancelAll()
        if phase == .paused { executor.isPaused = false }
        phaseBeforeConfirm = nil
        generation += 1
        if runsInstantly {
            // There is no model task to steer: whatever conversation is open is an earlier one, maybe with a
            // connection that isn't used any more. The new words are a request of their own.
            executor.taskEnded()
            startTask(instruction)
            return
        }
        let gen = generation
        stepCount = 0
        formatRetries = 0
        resetProgressTracking()

        if let unsent = unsentTaskInstruction {
            // The task's first message hasn't gone out yet (still observing): fold the new words into it.
            unsentTaskInstruction = "\(unsent); \(instruction)"
            currentTaskInstructions.append(instruction)
            if taskAwaitsCLI {
                phase = .starting // It goes out once the CLI is found.
            } else {
                phase = .thinking
                lookTask = Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
            }
            return
        }
        phase = .thinking

        pendingSteer = pendingSteer.map { "\($0); \(instruction)" } ?? instruction
        currentTaskInstructions.append(instruction)
        if turnInFlight {
            ignoredTurns += 1
            session.interrupt()
            steerAwaitsInterruptedResult = true
            scheduleSteerTimeout()
        } else if !steerAwaitsInterruptedResult {
            lookTask = Task { [weak self] in await self?.observeAndSend(.steer, wantScreenshot: false, generation: gen) }
        }
        // Otherwise the combined steer goes out when the interrupted turn's result arrives.
    }

    /// Safety net in case the interrupted turn's `result` never shows up.
    private func scheduleSteerTimeout() {
        guard steerTimeoutTask == nil else { return }
        let timeout = steerResultTimeout
        steerTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            self.steerTimeoutTask = nil
            if self.steerAwaitsInterruptedResult {
                agentLog.info("No result after interrupt; sending the new instruction anyway")
                self.sendPendingSteer()
            }
        }
    }

    private func sendPendingSteer() {
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
        guard pendingSteer != nil else { return }
        let gen = generation
        lookTask = Task { [weak self] in await self?.observeAndSend(.steer, wantScreenshot: false, generation: gen) }
    }

    func cancelLook() {
        lookTask?.cancel()
        lookTask = nil
    }

    func clearSteer() {
        pendingSteer = nil
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
    }

    // MARK: Observing and sending

    enum Outgoing {
        case task
        case steer
        /// `note`: something about its task the model of an agent's task has to know.
        case continuation(extraFeedback: [String], note: String? = nil)
        case formatReminder(problems: [String])
    }

    /// Observes and sends `outgoing`. With `settle`, a continuation looks again while the screen still
    /// matches the one its batch acted on (see `SettleTracker`), so a slow app isn't reported as unchanged.
    /// `isSecondLook`: a “No screenshots” switch changed during the first one.
    func observeAndSend(_ outgoing: Outgoing, wantScreenshot: Bool, generation gen: Int,
                        settle: (plan: SettleTracker.Plan, batchEnded: ContinuousClock.Instant)? = nil, isSecondLook: Bool = false) async {
        guard gen == generation, !Task.isCancelled else { return }
        // A new task may already be here while the previous drag is releasing its button.
        if case .task = outgoing, !executor.isIdle { await executor.drain() }
        let current = settingsForLooking()
        let clock = ContinuousClock()
        let started = clock.now
        let rulesVersion = screenshotRulesVersion()
        guard var observation = await observeOnce(current, modelAsked: wantScreenshot, generation: gen) else { return }
        if !isAgentTask, // It goes on without pictures.
           ownTaskAllowsScreenshots(observation), // So does this one.
           current.screenshotPolicy != .never,
           !observation.screenRecordingAvailable,
           current.screenshotPolicy == .always || wantScreenshot {
            stopForMissingPermission(.screenRecording)
            return
        }
        var readStarted = started
        var settleMs: Int?
        if let settle, case .continuation = outgoing, !pendingBatch.isEmpty {
            // Each look again decides on the screenshot in its own pass (after the walk, one encode), so the
            // look that ends the settle already carries one under the same policy and isn't read again.
            let policy = current.screenshotPolicy
            let threshold = current.sparseElementThreshold
            let modelAsked = wantScreenshot
            let screenshotIf: @Sendable (ScreenObservation) -> Bool = { candidate in
                AgentController.needsScreenshot(policy: policy, modelAsked: modelAsked, observation: candidate,
                                                sparseThreshold: threshold)
            }
            guard let settled = await self.settle(settle.plan, baseline: lastScreenFingerprint, batchEnded: settle.batchEnded,
                                                  first: (observation, started), generation: gen,
                                                  screenshotIf: screenshotIf, wholeDisplay: wantScreenshot) else { return }
            if settled.reads > 1 {
                observation = settled.observation
                readStarted = settled.lastReadStarted
                settleMs = Self.milliseconds(started.duration(to: readStarted))
            }
        }
        // Nothing suspends from here to `session.send`.
        let isOutdated = screenshotRulesVersion() != rulesVersion
        guard !isOutdated || isSecondLook else {
            await observeAndSend(outgoing, wantScreenshot: wantScreenshot, generation: gen, settle: settle, isSecondLook: true)
            return
        }
        if isOutdated { observation.screenshotJPEG = nil } // Once more it changed: this message goes without a picture.
        var outgoing = outgoing
        if isAgentTask, !hasScreenshots(observation) { observation.screenshotJPEG = nil } // Also when that changed during the look.
        let isKeptOut = !isAgentTask && !ownTaskAllowsScreenshots(observation)
        // One that is missing only because a switch changed may come the next time.
        if wantScreenshot, observation.screenshotJPEG == nil, isKeptOut || isAgentTask && !(isOutdated && hasScreenshots(observation)) {
            missingScreenshots += 1
            guard missingScreenshots < 2 else {
                if isKeptOut { ui.agentSaid(L10n.format("agent.screenshots.kept_out", observation.appName)) }
                finishTask(as: .because(.screenUnreadable))
                return
            }
            if case let .continuation(feedback, nil) = outgoing {
                outgoing = .continuation(extraFeedback: feedback, note: isAgentTask ? TurnMessage.noScreenshots
                    : TurnMessage.noScreenshots(of: observation.appName))
            }
        }
        let perceptionMs = Self.milliseconds(readStarted.duration(to: clock.now))
        send(outgoing, observation: observation, perceptionMs: perceptionMs, settleMs: settleMs)
        if isAgentTask, wantScreenshot { turn.answersPictureRequest = observation.screenshotJPEG != nil }
    }

    /// One observation under the screenshot policy. nil when a stop or steer abandoned the task meanwhile.
    /// A screenshot the model asked for covers the whole display (not just the front window): what it looks
    /// for may be outside the window.
    func observeOnce(_ current: AgentSettings, modelAsked: Bool, generation gen: Int) async -> ScreenObservation? {
        guard gen == generation, !Task.isCancelled else { return nil }
        let upFront = Self.screenshotUpFront(policy: current.screenshotPolicy, modelAsked: modelAsked)
        var observation: ScreenObservation
        if upFront || current.screenshotPolicy == .never {
            guard let read = await readScreen(generation: gen, include: upFront, wholeDisplay: modelAsked) else { return nil }
            observation = read
        } else {
            // `.auto`: only pay for a screenshot once the element list turns out not to be enough. The
            // perception layer decides that in the same pass, right after reading the tree.
            let policy = current.screenshotPolicy
            let threshold = current.sparseElementThreshold
            let needsScreenshot: @Sendable (ScreenObservation) -> Bool = { candidate in
                AgentController.needsScreenshot(policy: policy, modelAsked: false, observation: candidate,
                                                sparseThreshold: threshold)
            }
            guard let read = await readScreen(generation: gen, screenshotIf: needsScreenshot) else { return nil }
            observation = read
        }
        guard gen == generation, !Task.isCancelled else { return nil }
        if current.screenshotPolicy == .never { observation.screenshotJPEG = nil }
        return observation
    }

    /// Also used by each settle re-read, including the final check of done.
    private func readScreen(generation gen: Int, include: Bool = false, wholeDisplay: Bool = false,
                            screenshotIf: (@Sendable (ScreenObservation) -> Bool)? = nil) async -> ScreenObservation? {
        let view = isAgentTask ? agentTaskView : nil
        for _ in 0...1 {
            let before = await view?()
            guard gen == generation, !Task.isCancelled, view == nil || before != nil else { return nil }
            var screen: ScreenObservation
            if let screenshotIf {
                screen = await perception.observe(screenshotIf: screenshotIf, wholeDisplay: wholeDisplay || view != nil)
            } else {
                screen = await perception.observe(includeScreenshot: include, wholeDisplay: wholeDisplay || view != nil)
            }
            guard gen == generation, !Task.isCancelled else { return nil }
            guard let before, let view, let app = agentTask?.app else { return screen }
            guard let after = await view(), gen == generation, !Task.isCancelled else { return nil }
            guard before == after, screen.pid == after.pid,
                  screen.bundleID?.lowercased() == app.bundleID.lowercased() else { continue }
            screen.runningApps = [app.name]
            return screen
        }
        endAgentTask(.appLeft)
        return nil
    }

    private struct Settled {
        var observation: ScreenObservation
        var reads: Int
        var lastReadStarted: ContinuousClock.Instant
    }

    /// Looks at the screen on `plan`'s schedule until it shows the batch's effect (or `goal` is met) or the
    /// plan runs out; the continuation and the done check share it. Looks after `first` carry a screenshot
    /// only when `screenshotIf` asks for one, and cover the whole display with `wholeDisplay` (see `observeOnce`).
    /// nil when a stop or steer abandoned the task meanwhile.
    private func settle(_ plan: SettleTracker.Plan, baseline: Int?, batchEnded: ContinuousClock.Instant,
                        first: (observation: ScreenObservation, started: ContinuousClock.Instant)?, generation gen: Int,
                        goal: ((ScreenObservation) -> Bool)? = nil,
                        screenshotIf: (@Sendable (ScreenObservation) -> Bool)? = nil,
                        wholeDisplay: Bool = false) async -> Settled? {
        let clock = ContinuousClock()
        guard gen == generation, !Task.isCancelled else { return nil }
        var tracker = SettleTracker(baseline: baseline, plan: plan)
        var observation: ScreenObservation
        var started: ContinuousClock.Instant
        if let first {
            (observation, started) = first
        } else {
            started = clock.now
            guard let read = await readScreen(generation: gen) else { return nil }
            observation = read
            guard gen == generation, !Task.isCancelled else { return nil }
        }
        while true {
            let step = tracker.record(fingerprint: ScreenFingerprint.of(observation), at: batchEnded.duration(to: clock.now),
                                      goalMet: goal?(observation))
            switch step {
            case .finish:
                return Settled(observation: observation, reads: tracker.reads, lastReadStarted: started)
            case let .wait(pause):
                try? await Task.sleep(for: pause)
                guard gen == generation, !Task.isCancelled else { return nil }
                started = clock.now
                guard let read = await readScreen(generation: gen, wholeDisplay: wholeDisplay, screenshotIf: screenshotIf) else { return nil }
                observation = read
                guard gen == generation, !Task.isCancelled else { return nil }
            }
        }
    }

    /// How a continuation settles after `batch` (see `SettleTracker`).
    private func continuationSettlePlan(after batch: [Action]) -> SettleTracker.Plan {
        let opensApp = batch.contains { if case .open = $0 { return true } else { return false } }
        return SettleTracker.Plan(recheckWaits: settleRechecks, quiet: settleQuiet,
                                  cap: opensApp ? settleCapAfterOpen : settleCap)
    }

    /// The `<screen>` block for `observation`: the full element list, or a change list against the full list
    /// the model last saw (see `ScreenListMemory`). A new task or instruction, a format reminder and the
    /// screen after a failed or refused step (`forceFull`) always carry the full list.
    func screenText(_ observation: ScreenObservation, feedback: [String], forceFull: Bool) -> String {
        let full = forceFull || nextScreenInFull
        nextScreenInFull = false
        let visible = session.keepsEarlierScreens && contextTokens < Self.changeListTokenLimit
        return screenLists.render(observation, feedback: feedback, forceFull: full, baseVisible: visible).text
    }

    private func send(_ outgoing: Outgoing, observation: ScreenObservation, perceptionMs: Int, settleMs: Int? = nil) {
        // Looking at the screen took a while, and this is the last moment before it is shared.
        guard !stopIfConnectionChanged(beforeSending: true) else { return }
        let text: String
        switch outgoing {
        case .task:
            guard let instruction = unsentTaskInstruction else { return }
            // Nothing has gone out yet: the model may have stopped being ready while the screen was read.
            guard modelMayStart(settings()), !handoverIsModelSelectionInProgress() else {
                refuseModelRequest(instruction)
                return
            }
            guard verifySubstituteBeforeNormalTaskSend() else { return }
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = screenText(observation, feedback: executor.takeFeedback(), forceFull: true)
            if case let .fromAgent(app) = taskKind {
                text = TurnMessage.agentTask(instruction, app: app.name, images: hasScreenshots(observation), observation: screen)
            } else if case .runningSuccessor = handoverState {
                text = HandoverPromptBuilder.buildNewTaskForSuccessor(instruction: instruction, freshScreen: screen)
            } else {
                text = TurnMessage.task(instruction, observation: screen)
            }
        case .steer:
            guard let instruction = pendingSteer else { return }
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = screenText(observation, feedback: executor.takeFeedback(), forceFull: true)
            text = TurnMessage.steer(instruction, observation: screen)
        case let .continuation(extraFeedback, note):
            // A step failed or was refused: the model may have misread the screen, so it gets the whole list.
            let stepFailed = drainedFailure != nil
            if let failure = drainedFailure, failedTurnsExhausted(failure, observation: observation) {
                pendingBatch = []
                ui.agentSaid("I stopped: commands kept failing. The last one, “\(failure.command)”, failed: \(failure.error)")
                finishTask(as: .because(.notCompleted))
                return
            }
            let progress = progressNotes(for: observation, afterBatch: pendingBatch)
            pendingBatch = []
            if progress.stop {
                ui.agentSaid("I stopped: the same steps kept repeating without changing anything.")
                finishTask(as: .because(.notCompleted))
                return
            }
            let feedback = executor.takeFeedback() + extraFeedback + progress.notes
            let screen = screenText(observation, feedback: feedback, forceFull: stepFailed)
            text = note.map { TurnMessage.note($0, observation: screen) } ?? TurnMessage.continuation(observation: screen)
        case let .formatReminder(problems):
            // The next batch acts on this screen: the done check and the settle compare with it.
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = screenText(observation, feedback: executor.takeFeedback(), forceFull: true)
            text = isAgentTask ? TurnMessage.endingReminder(observation: screen, problems: problems)
                : TurnMessage.formatReminder(observation: screen, problems: problems)
        }

        do {
            try session.send(text: text, imageJPEG: observation.screenshotJPEG, priority: nil)
        } catch ClaudeSessionError.accountChanged {
            endTaskAfterConnectionChange()
            return
        } catch {
            screenLists.reset() // The model never got this screen.
            fail(with: error)
            return
        }
        var gateScreen = observation
        gateScreen.screenshotJPEG = nil
        screenForGate = gateScreen

        switch outgoing {
        case .task:
            returnableInstruction = unsentTaskInstruction
            unsentTaskInstruction = nil
        case .steer:
            returnableInstruction = pendingSteer
            pendingSteer = nil
        case .continuation, .formatReminder:
            returnableInstruction = nil
        }
        shown = (launchSettings?.connection, false)
        parser.reset()
        turn = TurnState(sentAt: ContinuousClock.now, perceptionMs: perceptionMs, settleMs: settleMs)
        let running = launchSettings ?? settings()
        perf.sent(model: running.model, effort: effectiveEffort() ?? running.effort, perceptionMs: perceptionMs)
        batchFailure = nil // `takeFeedback()` above also ended the executor's dropping.
        outstandingTurns += 1
        conversationTurns += 1
        lastActivity = Date()
        setWorkingPhase(.thinking)
    }

    /// In `.auto` mode a screenshot is taken up front only when the model asked for one.
    nonisolated static func screenshotUpFront(policy: ScreenshotPolicy, modelAsked: Bool) -> Bool {
        switch policy {
        case .always: return true
        case .never: return false
        case .auto: return modelAsked
        }
    }

    /// Whether the message for `observation` should carry a screenshot.
    /// `.auto`: when the model asked, Accessibility is unavailable, or the element list (menu bar
    /// excluded) is sparser than `sparseThreshold` — typical of games, canvases and some web apps.
    nonisolated static func needsScreenshot(policy: ScreenshotPolicy, modelAsked: Bool, observation: ScreenObservation,
                                            sparseThreshold: Int) -> Bool {
        switch policy {
        case .always: return true
        case .never: return false
        case .auto:
            if modelAsked || !observation.accessibilityAvailable { return true }
            let count = observation.elements.reduce(0) { $1.isMenuBarItem ? $0 : $0 + 1 }
            return count < sparseThreshold
        }
    }

    // MARK: Stream events

    struct TurnState {
        var sentAt: ContinuousClock.Instant?
        var perceptionMs: Int?
        /// Time spent looking again after the first look, until the screen showed the last batch's effect.
        var settleMs: Int?
        var firstTokenMs: Int?
        var firstActionMs: Int?
        /// Text deltas arrived for the current message (so its full `assistant` copy must not run again).
        var deltasInMessage = false
        var sawDone = false
        /// How an agent's task ended, other than with `done`.
        var ending: AgentTaskEnding?
        var sawLook = false
        var wantScreenshot = false
        var sawUIAction = false
        /// A command that touches the UI was refused before it ran (it isn't in `uiActions`).
        var refusedUIAction = false
        /// In an agent's task: the message of this turn carried a picture the model had asked for.
        var answersPictureRequest = false
        /// In an agent's task: a step failed or was refused in this turn (`AgentController.failedStep`).
        var failedAStep = false
        /// Any command or prose (anything but invalid lines).
        var hadValidOutput = false
        var invalid: [String] = []
        /// Text of a CLI-generated (`<synthetic>`) message, usually an error notice.
        var syntheticText: String?
        /// The text of a `confirm` that is the latest command touching the UI: it stands in for the risk
        /// gate's question about the next command when it names the same step (`RiskGate.covers`).
        var lastConfirm: String?
        /// `done` or `look` ended the batch: later lines are not run (`look` means "show me first").
        var closedBy: String?
        var ignoredAfterEnd = 0
        /// A line was refused before it ran (a missing id, an unterminated quote, an invalid line after
        /// commands): later lines are not run, since they were planned on it.
        var halted = false
        /// Short descriptions of the lines not run because of `halted`.
        var notRun: [String] = []
        /// The target of an `open` in this batch: later commands probably go to that app.
        var openedApp: String?
        /// No command touching the UI came after that `open`. A later click or key may hand off to another
        /// app on purpose (Calendar's Join opens Zoom), so only then must the opened app be in front.
        var openIsLastUI = false
        /// The opened app the done check expects in front.
        var doneCheckApp: String? { openIsLastUI ? openedApp : nil }
        /// The commands of this turn that touch the UI (for spotting a batch that repeats without effect).
        var uiActions: [Action] = []
    }

    private func handle(_ event: ClaudeEvent) {
        // A reply to what the earlier account was sent: neither its text nor its commands count any more. (A failure
        // says itself what happened.)
        switch event {
        case .textDelta, .messageStop, .assistant(text: _, synthetic: false): // The stop completes the last line.
            if acceptingStream, stopIfConnectionChanged() { return }
        case let .result(result) where !result.isError:
            if acceptingStream, stopIfConnectionChanged() { return }
        default:
            break
        }
        switch event {
        case .messageStart:
            guard takesOutput else { return }
            dropOpenSay()
            parser.reset()
            turn.deltasInMessage = false
        case let .textDelta(text):
            guard takesOutput else { return }
            turn.deltasInMessage = true
            noteFirstToken()
            process(parser.stream(text))
        case .messageStop:
            guard takesOutput else { return }
            process(parser.finishStream())
        case let .assistant(text, synthetic):
            guard acceptingStream else { return }
            if synthetic {
                turn.syntheticText = text
            } else if !turn.deltasInMessage, !text.isEmpty {
                // Partial messages are missing: run the complete message instead.
                noteFirstToken()
                process(parser.stream(text))
                process(parser.finishStream())
            }
        case let .result(result):
            handleResult(result)
        case .thinkingDelta, .blockStart(type: "thinking"), .blockStart(type: "redacted_thinking"):
            // The block's start counts too: a model may send a thinking block without showing any of it.
            if acceptingStream { perf.mark(.firstThinking) }
        case .planLimitDetected:
            handlePlanLimitDetected()
        case .pictureNotRead:
            if acceptingStream { pictureWasNotRead() }
        case .initialized, .blockStart, .controlResponse, .controlRequest, .rateLimit, .other:
            break
        }
    }

    private func noteFirstToken() {
        if turn.firstTokenMs == nil { turn.firstTokenMs = Self.elapsedMilliseconds(since: turn.sentAt) }
        perf.mark(.firstText)
    }

    /// Shows the reply being written, unless something before it in the turn hasn't happened yet (a queued click,
    /// a question) or the line won't run: then it appears when its turn comes, as a whole.
    private func showOpenSay(adding delta: String) {
        openSay.text += delta
        guard openSay.isShown
                || (turn.closedBy == nil && !turn.halted && batchFailure == nil && executor.isIdle) else { return }
        guard openSay.text.contains(where: { !$0.isWhitespace }) else { return }
        openSay.isShown = true
        saidEarly = true
        ui.agentSaying(openSay.text)
        perf.mark(.firstVisibleSay)
    }

    /// The line being written will not run: takes its text off the screen.
    private func dropOpenSay() {
        if openSay.isShown {
            saidEarly = false
            ui.agentSaying(nil)
        }
        openSay = ("", false)
    }

    /// Nothing more of this turn runs: takes a reply that only showed early off the screen.
    func dropSayPreview() {
        dropOpenSay()
        if saidEarly {
            saidEarly = false
            ui.agentSaying(nil)
        }
    }

    private func process(_ events: [StreamingActionParser.Event]) {
        for event in events {
            guard takesOutput else { return } // A callback may have stopped or steered us.
            let result: ParseResult
            switch event {
            case let .sayDelta(delta):
                showOpenSay(adding: delta)
                continue
            case .sayDropped:
                dropOpenSay()
                continue
            case let .ending(ending):
                openSay = ("", false)
                guard turn.closedBy == nil else {
                    turn.ignoredAfterEnd += 1
                    continue
                }
                turn.hadValidOutput = true
                turn.ending = ending
                turn.closedBy = ending.command
                endWhenQueueIsDone(ending)
                continue
            case let .result(parsed):
                openSay = ("", false) // Complete: the executor says it next.
                result = parsed
            }
            // Block unknown effects before anything else (a `done` before it, a failed or refused line, the risk gate).
            if case let .action(action) = result, refuseIfBlocked(action) { return }
            if let closedBy = turn.closedBy {
                turn.ignoredAfterEnd += 1
                agentLog.info("Ignored a line after \(closedBy, privacy: .public)")
                continue
            }
            switch result {
            case .action(.done):
                turn.hadValidOutput = true
                turn.sawDone = true
                turn.closedBy = "done"
            case let .action(.look(screenshot)):
                turn.hadValidOutput = true
                turn.sawLook = true
                turn.wantScreenshot = turn.wantScreenshot || screenshot
                turn.closedBy = "look"
            case let .action(action):
                if turn.halted {
                    turn.notRun.append(action.shortDescription)
                } else if batchFailure == nil, let problem = ElementTargetCheck.problem(for: action, in: screenForGate) {
                    turn.hadValidOutput = true // A command, just not one that can run: no format reminder.
                    turn.refusedUIAction = action.touchesUI
                    turn.invalid.append("could not run '\(action.shortDescription)': \(problem)")
                    halt(command: action.shortDescription, error: problem)
                    noteFailedStep(action.shortDescription, problem)
                } else {
                    enqueue(action)
                }
            case let .prose(text):
                if turn.halted {
                    turn.notRun.append(text.truncatedForDisplay(40))
                } else {
                    enqueue(.say(text))
                }
            case let .invalid(line, reason):
                turn.invalid.append("could not run '\(line)': \(reason)")
                // Later lines may depend on this one: a half-typed message must not be sent by the next
                // `key enter`, and a step missing from the middle of a batch leaves the rest aimed wrong.
                // In an agent's task that goes for every line, so a failure before the end always takes the end back.
                if !turn.halted, isAgentTask || turn.sawUIAction || reason == ActionParser.unterminatedQuoteReason {
                    halt(command: line.truncatedForDisplay(40), error: reason)
                    // A word that isn't an end, or an end without its words, says nothing about the steps before it.
                    if reason != ActionParser.notAnEndingReason, reason != ActionParser.wordlessEndingReason {
                        noteFailedStep(line.truncatedForDisplay(40), reason)
                    }
                }
            }
        }
    }

    /// Stops running the rest of the turn's lines and refuses its `done`.
    private func halt(command: String, error: String) {
        turn.halted = true
        if batchFailure == nil { batchFailure = (command, error) }
    }

    private func enqueue(_ action: Action) {
        turn.hadValidOutput = true
        if batchFailure != nil {
            // A command failed: the executor drops this one and reports it with the rest of the batch.
            executor.enqueue(action)
            return
        }
        if action.touchesUI {
            turn.sawUIAction = true
            turn.uiActions.append(action)
        }
        if turn.firstActionMs == nil { turn.firstActionMs = Self.elapsedMilliseconds(since: turn.sentAt) }
        // The prompt asks for `confirm` right before anything outward-facing or destructive; when the
        // model left it out, or its confirm names something else, ask the user anyway.
        var askFirst: String?
        if let question = RiskGate.riskQuestion(for: action, screen: screenForGate, openedApp: turn.openedApp),
           !(turn.lastConfirm.map { RiskGate.covers($0, question) } ?? false) {
            // An agent's action first has to pass the gates before the risk, so its question goes along with it.
            // Nobody answers it: it tells the user what is left.
            if case .fromAgent(let app) = taskKind { askFirst = AgentTaskStep.left(of: action, on: screenForGate).words(in: app) } else { executor.enqueue(.confirm(question.text)) }
        }
        switch action {
        case let .confirm(text):
            turn.lastConfirm = text
        case let .open(target):
            turn.openedApp = target
            turn.openIsLastUI = true
            turn.lastConfirm = nil
        default:
            if action.touchesUI {
                turn.lastConfirm = nil
                turn.openIsLastUI = false
            }
        }
        if let askFirst { executor.enqueue(action, askingFirst: askFirst) } else { executor.enqueue(action) }
        setWorkingPhase(.acting)
    }

    private func handleResult(_ result: TurnResult) {
        guard outstandingTurns > 0 else { return }
        lastActivity = Date()
        if let tokens = result.conversationTokens, tokens > 0 { contextTokens = tokens }
        if ignoredTurns > 0 {
            // The result of a turn we interrupted.
            if let provider = limitAwaitingDate {
                limitAwaitingDate = nil
                if case let .planLimit(resetsAt) = result.errorKind, !result.endedWithTheConnection {
                    recordLimitOfAgentTask(provider, resetsAt: resetsAt)
                }
            }
            outstandingTurns -= 1
            ignoredTurns -= 1
            if agentTaskIsOver, !phase.isBusy, outstandingTurns == 0 { replaceConversation() }
            if ignoredTurns == 0, steerAwaitsInterruptedResult { sendPendingSteer() }
            return
        }
        perf.turnEnded(result)
        if result.terminalReason == TurnResult.outputLimitReason {
            // The reply stopped at the output limit mid-line: running that line would run a cut-off command
            // (`click #1` of `click #12`, `type "hello wor`).
            let cutOff = parser.pending.trimmingCharacters(in: .whitespacesAndNewlines)
            dropOpenSay()
            parser.reset()
            if !cutOff.isEmpty {
                turn.invalid.append("your reply was cut off at the output limit, so its last line '\(cutOff)' was not run; keep replies short")
            }
        } else if result.isError {
            // The task ends: a half-received last line must not run.
            dropOpenSay()
            parser.reset()
        } else {
            let tailGeneration = generation
            process(parser.finishStream())
            if generation != tailGeneration {
                // A blocked action (`refuseBlockedAction`): its stop took this turn for one still running
                // and counted it as interrupted. This is its result: nothing more of it counts.
                outstandingTurns = max(0, outstandingTurns - 1)
                ignoredTurns = max(0, ignoredTurns - 1)
                return
            }
        }
        outstandingTurns -= 1
        let finished = turn
        let gen = generation

        // A CLI notice (e.g. "API Error: …") instead of any model output is a failure even if the
        // result isn't flagged as one.
        let onlyCLINotice = !(finished.syntheticText ?? "").isEmpty && !finished.hadValidOutput && finished.invalid.isEmpty
        if handleResultWhileHandoverPaused(result, syntheticText: finished.syntheticText) {
            return
        }
        if result.isError || onlyCLINotice {
            if handleHandoverTurnResult(result, syntheticText: finished.syntheticText) {
                return
            }
            if result.endedWithTheConnection {
                let refused = result.terminalReason == TurnResult.connectionLostReason ? nil : returnableInstruction
                endTaskAfterConnectionChange(result.text ?? ConnectionIdentity.changedMessage, refused: refused,
                                             saysSo: result.terminalReason != TurnResult.connectionUnavailableReason)
                return
            }
            failTurn(result, syntheticText: finished.syntheticText)
            return
        }
        // If we had started freezing after `.planLimitDetected` and a non-error result arrived instead, unfreeze.
        if case .freezing = handoverState {
            _ = handleHandoverTurnResult(result, syntheticText: finished.syntheticText)
        }

        let metrics = TurnMetrics(firstTokenMs: finished.firstTokenMs, firstActionMs: finished.firstActionMs,
                                  turnMs: Self.elapsedMilliseconds(since: finished.sentAt),
                                  perceptionMs: finished.perceptionMs, settleMs: finished.settleMs)
        lastMetrics = metrics
        ui.agentMetrics(metrics)

        Task { [weak self, executor] in
            await executor.drain()
            self?.turnDrained(finished, generation: gen)
        }
    }

    /// Every command of the finished turn ran: decide whether to finish, pause or continue.
    private func turnDrained(_ finished: TurnState, generation gen: Int) {
        guard gen == generation else { return }
        // Read live: a command can fail during the drain, after `finished` was copied.
        let failure = batchFailure
        drainedFailure = nil
        if failure == nil, finished.sawUIAction {
            consecutiveFailedTurns = 0
            lastFailure = nil
        }
        if case let .fromAgent(app) = taskKind, !turn.failedAStep, finished.uiActions.contains(where: { $0.change(in: app) != .no }) {
            failedStep = nil // Something has worked since. Only looking around doesn't count.
        }
        // `endWhenQueueIsDone` waits for the same queue and ends the task.
        if finished.ending != nil, failure == nil { return }
        if finished.sawDone, failure == nil {
            if let failedStep, !askedAboutFailedStep { // Only in an agent's task.
                guard !endsAtStepLimit(settings()) else { return }
                askedAboutFailedStep = true
                lookAgain(with: TurnMessage.didItSucceed(after: failedStep), feedback: Self.skippedLineNotes(finished, failure: nil))
                return
            }
            if finished.sawUIAction,
               DoneCheck.needsCheck(lastUIAction: finished.uiActions.last, openedApp: finished.doneCheckApp,
                                    focused: screenForGate?.elements.first(where: \.focused)) {
                verifyDone(finished, generation: gen)
            } else if isAgentTask {
                lookTask = Task { [weak self] in await self?.acceptDone(generation: gen) }
            } else {
                finishTask(as: .done)
            }
            return
        }
        let problems = finished.invalid + Self.skippedLineNotes(finished, failure: failure)
        let onlyInvalid = !finished.invalid.isEmpty && !finished.hadValidOutput
        // An agent's task: neither a step nor an end, whatever else is in the reply. (An end that a failure took back is one.)
        let needsReminder = isAgentTask ? !(finished.sawUIAction || finished.sawLook || finished.refusedUIAction
                                            || finished.sawDone || finished.ending != nil) : onlyInvalid
        guard needsReminder ? formatRetries < 1 : failure != nil || finished.sawUIAction || finished.sawLook else {
            if onlyInvalid { ui.agentSaid(L10n.tr("agent.error.invalid_commands")) }
            // Only say/annotations/prose: the model answered. In an agent's task it was reminded to say how it ended.
            finishTask(as: .because(.notCompleted))
            return
        }
        let current = settings()
        guard !endsAtStepLimit(current) else { return }
        stepCount += 1
        let outgoing: Outgoing
        if needsReminder {
            formatRetries += 1
            outgoing = .formatReminder(problems: problems)
        } else {
            outgoing = .continuation(extraFeedback: problems)
            // Judged with the screen read after the batch (`failedTurnsExhausted`), when it goes out.
            drainedFailure = failure
        }
        pendingBatch = finished.uiActions
        let batchEnded = ContinuousClock.now
        let firstLookMs = finished.sawUIAction ? max(0, current.settleDelayMs) : 0
        // Look again while the screen looks unchanged, unless nothing in the batch would show, a command
        // failed (the model hears about that anyway), or the element tree can't show the effect (a point
        // click or drag on a canvas, a sparse screen where pixels matter): those looks would only run to the cap.
        let sparse = screenForGate.map {
            Self.needsScreenshot(policy: .auto, modelAsked: false, observation: $0, sparseThreshold: current.sparseElementThreshold)
        } ?? true
        let settle = !needsReminder && failure == nil && SettleTracker.expectsVisibleChange(finished.uiActions)
            && SettleTracker.treeCanShowEffect(of: finished.uiActions, actedOnSparseScreen: sparse)
            ? (plan: continuationSettlePlan(after: finished.uiActions), batchEnded: batchEnded) : nil
        lookTask = Task { [weak self] in
            if firstLookMs > 0 {
                // Let the UI catch up before looking; a stop or steer abandons this via the generation.
                try? await Task.sleep(for: .milliseconds(firstLookMs))
            }
            guard let self, gen == self.generation else { return }
            await self.observeAndSend(outgoing, wantScreenshot: finished.wantScreenshot, generation: gen, settle: settle)
        }
    }

    /// Asked before the model gets another message in the same task: ends it when there are no steps left.
    private func endsAtStepLimit(_ current: AgentSettings) -> Bool {
        guard stepCount >= current.maxStepsPerTask else { return false }
        ui.agentSaid(L10n.format("agent.paused.max_steps", String(stepCount)))
        lastTaskHitStepLimit = !isAgentTask
        // "keep going" should still hear what the last batch did. An agent's task has no "keep going".
        finishTask(as: .because(.stepLimit), keepFeedback: !isAgentTask)
        return true
    }

    /// Feedback about lines of the turn that were not run: after a refused line, and after `done` or `look`.
    private static func skippedLineNotes(_ finished: TurnState, failure: (command: String, error: String)?) -> [String] {
        var notes: [String] = []
        if !finished.notRun.isEmpty {
            notes.append("\(finished.notRun.count) later line(s) were not run because an earlier one could not run: "
                         + finished.notRun.prefix(5).joined(separator: "; "))
        }
        if finished.ignoredAfterEnd > 0, let closedBy = finished.closedBy {
            let advice = closedBy == "look" ? ": write commands after you see the new screen" : ""
            notes.append("\(finished.ignoredAfterEnd) line(s) after \(closedBy) were not run\(advice)")
        }
        if finished.sawDone, let failure {
            notes.append("your done was not accepted because “\(failure.command)” did not run; check the screen: if the "
                         + "earlier commands already did the task, reply with done alone; don't repeat a step that may have worked")
        }
        if let ending = finished.ending, let failure {
            notes.append("your \(ending.command) was not accepted because “\(failure.command)” did not run; check the screen, then go on "
                         + "or write it again")
        }
        return notes
    }

    // MARK: Checking done

    /// A `done` after a click, Return or app `open`: look until the screen shows the effect (or a short
    /// timeout), then finish, or tell the model once why the done was not accepted. This is the turn's
    /// only settle: the first look comes `settleDelayMs` after the batch, and the timeout counts from there too.
    private func verifyDone(_ finished: TurnState, generation gen: Int) {
        let current = settingsForLooking()
        let before = lastScreenFingerprint
        let batchEnded = ContinuousClock.now
        let firstLookMs = max(0, current.settleDelayMs)
        let lastUIAction = finished.uiActions.last
        let openedApp = finished.doneCheckApp
        // The app the executor's `open` actually brought forward: matched by pid, whatever its localized name.
        let openedPID = openedApp == nil ? nil : executor.openedAppPID
        let focused = screenForGate?.elements.first(where: \.focused)
        let threshold = current.sparseElementThreshold
        let plan = SettleTracker.Plan(recheckWaits: [doneCheckInterval], quiet: nil, cap: doneCheckTimeout)
        func refusal(_ observation: ScreenObservation) -> String? {
            DoneCheck.refusal(lastUIAction: lastUIAction, before: before, after: observation, openedApp: openedApp,
                              openedPID: openedPID, focused: focused, sparseThreshold: threshold)
        }
        lookTask = Task { [weak self] in
            if firstLookMs > 0 { try? await Task.sleep(for: .milliseconds(firstLookMs)) }
            guard let self, gen == self.generation else { return }
            guard let check = await self.settle(plan, baseline: before, batchEnded: batchEnded, first: nil, generation: gen,
                                                goal: { refusal($0) == nil }) else { return }
            guard let refusal = refusal(check.observation) else {
                await self.acceptDone(generation: gen)
                return
            }
            guard self.doneRefusals == 0 else {
                self.ui.agentSaid(L10n.tr("agent.done.uncertain"))
                self.finishTask(as: .because(.notCompleted)) // also drops the batch's feedback, so it can't reach the next task
                return
            }
            if self.isAgentTask, self.endsAtStepLimit(current) { return } // The user's own gets this one more look, as always.
            self.doneRefusals += 1
            self.stepCount += 1
            self.pendingBatch = [] // The refusal already says nothing changed.
            let feedback = ["You wrote done, but \(refusal). Look at the screen: if the task already took effect, reply "
                            + "with done alone; otherwise try another way. Don't repeat a send or submit that may have worked."]
            let outgoing = Outgoing.continuation(extraFeedback: feedback + finished.invalid
                                                 + Self.skippedLineNotes(finished, failure: nil))
            if Self.needsScreenshot(policy: current.screenshotPolicy, modelAsked: false, observation: check.observation,
                                    sparseThreshold: current.sparseElementThreshold) {
                // The check looked without a screenshot; this message should carry one.
                await self.observeAndSend(outgoing, wantScreenshot: false, generation: gen)
            } else {
                let readMs = Self.milliseconds(check.lastReadStarted.duration(to: ContinuousClock.now))
                self.send(outgoing, observation: check.observation, perceptionMs: readMs)
            }
        }
    }

    /// Ends the task. The executor's leftover feedback (results, failures, skip notes) is dropped so it can't
    /// reach an unrelated next task's first screen, unless `keepFeedback` (the step-limit pause, where
    /// "keep going" continues the same work). `end`: how it ended, for a task from an agent; every caller has to say.
    func finishTask(as end: AgentTaskEnd, keepFeedback: Bool = false) {
        settleAgentTask(end)
        let unsentAdditions = takeUnsentHandoverAdditions()
        releaseExecutor(cancelling: false, keepFeedback: keepFeedback)
        keepsFeedback = keepFeedback
        currentTaskInstructions = []
        abortHandoverTransition(keepUntilResetOverride: true)
        phase = .idle
        ui.agentActivity(nil)
        if let unsentAdditions {
            ui.agentInstructionNotSent(unsentAdditions)
        }
        perf.finishAgent(.done)
    }

    /// The one way the loop lets go of the executor when a task is over. A task from an agent has done so when it was settled.
    /// Results and skip notes of the last batch must not reach the next task's first screen, unless `keepFeedback`.
    func releaseExecutor(cancelling: Bool = true, keepFeedback: Bool = false) {
        guard !agentTaskIsOver else { return }
        if cancelling { executor.cancelAll() }
        if keepFeedback {
            executor.taskPausedAtStepLimit()
        } else {
            _ = executor.takeFeedback()
            executor.taskEnded()
        }
        executor.isPaused = false
    }

    // MARK: Failures

    func resolvedTurnErrorMessage(_ result: TurnResult, syntheticText: String?) -> String {
        let synthetic = syntheticText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if result.terminalReason == TurnResult.modelAPIErrorReason
            || result.terminalReason == TurnResult.dataRetentionRefusalReason {
            let text = (result.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? (synthetic.isEmpty ? L10n.tr("agent.error.generic_model") : synthetic) : text
        }
        let lowered = synthetic.lowercased()
        let isAuth = result.looksLikeAuthError || lowered.contains("login") || lowered.contains("log in")
            || lowered.contains("auth")
        let apiKeyText = [result.text ?? "", synthetic].first { $0.localizedCaseInsensitiveContains("api key") }
        if isAuth, let apiKeyText, !apiKeyText.isEmpty {
            return apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if isAuth {
            return L10n.tr("agent.error.claude_auth")
        } else if let text = result.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        } else if !synthetic.isEmpty {
            return synthetic
        } else {
            return L10n.tr("agent.error.claude_generic")
        }
    }

    func failTurn(_ result: TurnResult, syntheticText: String?) {
        var reason = AgentTaskReason.modelFailed
        if case .planLimit = result.errorKind { reason = .planLimit }
        endTaskWithError(resolvedTurnErrorMessage(result, syntheticText: syntheticText), reason: reason)
    }

    private func fail(with error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        endTaskWithError(message)
    }

    func endTaskWithError(_ message: String, reason: AgentTaskReason = .modelFailed) {
        settleAgentTask(.because(reason))
        let unsentAdditions = unsentTaskInstruction == nil ? takeUnsentHandoverAdditions() : nil
        generation += 1
        abortHandoverTransition(keepUntilResetOverride: true)
        cancelLook()
        dropSayPreview()
        releaseExecutor()
        clearSteer()
        lastUnsent = isAgentTask ? nil : unsentTaskInstruction.map {
            (text: $0, connection: taskConnection, isProven: session.isRunning, mayReturn: true)
        }
        unsentTaskInstruction = nil
        currentTaskInstructions = []
        returnableInstruction = nil
        taskAwaitsCLI = false
        phaseBeforeConfirm = nil
        ui.agentError(message)
        phase = .error(message)
        ui.agentActivity(nil)
        if let unsentAdditions {
            ui.agentInstructionNotSent(unsentAdditions)
        }
        perf.finishAgent(.error)
    }

    /// The process is gone, and the conversation and the proof of its account with it. What is on show goes when the
    /// next task starts, or at once with a running one. What the process wrote to stderr isn't shown: it can quote that
    /// conversation.
    private func sessionTerminated() {
        processLosses += 1
        resetConversation()
        launchSettings = nil
        shown?.isForeign = true
        lastUnsent?.isProven = false
        guard phase.isBusy, !runsInstantly else { return } // Commands without the model don't need it.
        endTaskAfterConnectionChange(L10n.tr("agent.error.claude_exited"), saysSo: false)
    }

    // MARK: Helpers

    /// Forget the turn counters of the previous CLI process (after a restart or exit). Callers only
    /// do this while no task is mid-flight (it is ending, or a new one is starting).
    func resetConversation() {
        if keepsFeedback {
            // Results of the conversation that ended: a new one must not hear them.
            _ = executor.takeFeedback()
            keepsFeedback = false
        }
        screenLists.reset()
        nextScreenInFull = false
        conversationTurns = 0
        contextTokens = 0
        lastTaskHitStepLimit = false
        lastActivity = nil
        outstandingTurns = 0
        ignoredTurns = 0
        limitAwaitingDate = nil
    }

    /// Sets a working phase, or records it to restore after a confirmation. A pause stays until
    /// `userResumed()` (or a steer) moves on.
    func setWorkingPhase(_ newPhase: AgentPhase) {
        switch phase {
        case .paused: break
        case .confirming: phaseBeforeConfirm = newPhase
        default: phase = newPhase
        }
    }

    /// Whether a conversation launched with `a` may go on with `b`.
    static func sameLaunchSettings(_ a: AgentSettings, _ b: AgentSettings) -> Bool {
        a.model == b.model && a.effort == b.effort && a.customInstructions == b.customInstructions
            && a.claudePath == b.claudePath && ConnectionIdentity.continues(a.connection, b.connection)
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant?) -> Int? {
        start.map { milliseconds($0.duration(to: ContinuousClock.now)) }
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }
}
