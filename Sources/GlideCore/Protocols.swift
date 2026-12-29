import CoreGraphics
import Foundation

// MARK: - Shared value types

public enum AgentPhase: Equatable, Sendable {
    case idle
    /// Launching / connecting to the Claude CLI.
    case starting
    /// Waiting for the model's first tokens.
    case thinking
    /// Running commands (the model may still be streaming).
    case acting
    /// Waiting for the user to approve a `confirm`.
    case confirming
    /// The user took over the mouse/keyboard; actions are paused.
    case paused
    case error(String)

    public var isBusy: Bool {
        switch self {
        case .starting, .thinking, .acting, .confirming, .paused: return true
        case .idle, .error: return false
        }
    }
}

public enum InputSource: Sendable, Equatable {
    case typed, voice
}

public enum ScreenshotPolicy: String, Sendable, CaseIterable, Equatable {
    /// Attach a screenshot on the first look at a task, when the element list is sparse,
    /// and whenever the model asks for one.
    case auto
    case always
    case never
}

/// A snapshot of the settings the agent loop needs, read at the start of each turn.
public struct AgentSettings: Sendable, Equatable {
    public var model: String
    public var effort: String
    public var maxStepsPerTask: Int
    public var screenshotPolicy: ScreenshotPolicy
    public var customInstructions: String
    /// Path to the `claude` binary; empty = auto-detect.
    public var claudePath: String
    /// Pause after a batch of UI commands before the first look, so the UI can update. If that look still
    /// shows the screen the batch acted on, the loop looks again for a short while (see `SettleTracker`).
    public var settleDelayMs: Int
    /// In `.auto` screenshot mode, attach a screenshot when fewer elements than this were found.
    public var sparseElementThreshold: Int
    /// Run simple requests ("open Safari", "new tab") without a model turn (see `InstantCommands`).
    public var instantCommands: Bool
    /// Whether an AI provider/model has been explicitly activated (or migrated from 0.5.1).
    public var aiActivated: Bool
    /// The service, server and account behind `model`. Another one starts a new conversation.
    public var connection: ConnectionIdentity?

    public init(model: String = "haiku", effort: String = "low", maxStepsPerTask: Int = 40,
                screenshotPolicy: ScreenshotPolicy = .auto, customInstructions: String = "",
                claudePath: String = "", settleDelayMs: Int = 120, sparseElementThreshold: Int = 12,
                instantCommands: Bool = true, aiActivated: Bool = true,
                connection: ConnectionIdentity? = nil) {
        self.instantCommands = instantCommands
        self.connection = connection
        self.aiActivated = aiActivated
        self.model = model
        self.effort = effort
        self.maxStepsPerTask = maxStepsPerTask
        self.screenshotPolicy = screenshotPolicy
        self.customInstructions = customInstructions
        self.claudePath = claudePath
        self.settleDelayMs = settleDelayMs
        self.sparseElementThreshold = sparseElementThreshold
    }
}

/// What we know about the local Claude Code CLI.
public struct ClaudeStatus: Sendable, Equatable {
    public var cliPath: String?
    public var version: String?
    public var loggedIn: Bool
    /// e.g. "claude.ai", "api_key", "none".
    public var authMethod: String?
    /// Human-readable detail or error.
    public var detail: String?

    public init(cliPath: String? = nil, version: String? = nil, loggedIn: Bool = false,
                authMethod: String? = nil, detail: String? = nil) {
        self.cliPath = cliPath
        self.version = version
        self.loggedIn = loggedIn
        self.authMethod = authMethod
        self.detail = detail
    }

    public var isInstalled: Bool { cliPath != nil }
}

/// Latency numbers for the most recent model turn.
public struct TurnMetrics: Sendable, Equatable {
    /// Message sent → first streamed token.
    public var firstTokenMs: Int?
    /// Message sent → first command started executing.
    public var firstActionMs: Int?
    /// Message sent → turn result.
    public var turnMs: Int?
    /// Time spent building the observation that started this turn.
    public var perceptionMs: Int?
    /// Time spent looking again after the first look, until the screen showed the previous batch's effect
    /// (or the wait ran out). nil when the first look was used.
    public var settleMs: Int?

    public init(firstTokenMs: Int? = nil, firstActionMs: Int? = nil, turnMs: Int? = nil, perceptionMs: Int? = nil,
                settleMs: Int? = nil) {
        self.firstTokenMs = firstTokenMs
        self.firstActionMs = firstActionMs
        self.turnMs = turnMs
        self.perceptionMs = perceptionMs
        self.settleMs = settleMs
    }
}

// MARK: - Component protocols (implemented in the app target, mocked in tests)

/// Builds `<screen>` observations.
@MainActor
public protocol Perceiving: AnyObject {
    /// Snapshot of the frontmost app. Should usually finish within ~250 ms.
    func observe(includeScreenshot: Bool) async -> ScreenObservation
    /// A snapshot that carries a screenshot only when `needsScreenshot` says the element list isn't
    /// enough (sparse, or no Accessibility), and Screen Recording is available. Implementations should
    /// decide right after reading the tree and capture in the same pass, for the display and canvas
    /// already worked out (any frame since the pass started will do), instead of observing twice.
    /// `needsScreenshot` is pure and may be called on any thread. The default implementation observes
    /// a second time with a screenshot.
    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation
    /// `observe(includeScreenshot:)`, or with `wholeDisplay` a canvas (and screenshot) covering the whole display,
    /// never cropped to the front window: for a screenshot the model asked for, since what it looks for may lie
    /// outside the window (the Dock, a menu bar extra, another app). The default ignores `wholeDisplay`.
    func observe(includeScreenshot: Bool, wholeDisplay: Bool) async -> ScreenObservation
    /// `observe(screenshotIf:)`, with `wholeDisplay` as in `observe(includeScreenshot:wholeDisplay:)`.
    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool,
                 wholeDisplay: Bool) async -> ScreenObservation
}

extension Perceiving {
    @MainActor
    public func observe(includeScreenshot: Bool, wholeDisplay: Bool) async -> ScreenObservation {
        await observe(includeScreenshot: includeScreenshot)
    }

    @MainActor
    public func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool,
                        wholeDisplay: Bool) async -> ScreenObservation {
        await observe(screenshotIf: needsScreenshot)
    }

    @MainActor
    public func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation {
        let first = await observe(includeScreenshot: false)
        guard !Task.isCancelled, first.screenshotJPEG == nil, first.screenRecordingAvailable, needsScreenshot(first) else { return first }
        return await observe(includeScreenshot: true)
    }
}

/// Runs actions in order, one at a time.
///
/// When a command that touches the UI fails, or the user declines a confirmation, the executor drops
/// the rest of the queue and every action enqueued after it until `takeFeedback` or `cancelAll`, and
/// reports what it skipped in the feedback (see `BatchDrop`). It still calls `executorDidFail`.
@MainActor
public protocol ActionExecuting: AnyObject {
    var delegate: ActionExecutorDelegate? { get set }
    /// While true, the queue waits (user took over the mouse/keyboard).
    var isPaused: Bool { get set }
    /// Queue an action behind those already queued. Returns immediately. Control actions
    /// (`look`, `done`) are ignored by the executor; the agent loop handles them.
    func enqueue(_ action: Action)
    /// Bind instant shortcuts to the current recipient before the queue can yield.
    func enqueueInstant(_ action: Action)
    /// Suspends until every queued action has finished (or the queue was cancelled).
    func drain() async
    /// Drops queued actions and abandons the one in flight as soon as possible.
    func cancelAll()
    /// Results and errors since the last call, for the next `<screen>`'s feedback section.
    func takeFeedback() -> [String]
    /// The task is over: nothing it noted about the focus applies to the next one.
    func taskEnded()
    /// The task paused at the step limit: focus notes and step log reset, while remembered typed lines
    /// stay as uncertain because "keep going" continues the same work.
    func taskPausedAtStepLimit()
    /// The pid of the app the batch's last `open` brought (or was bringing) to the front, until
    /// `takeFeedback` or `cancelAll`; nil when no `open` ran or it opened nothing with a pid.
    var openedAppPID: Int32? { get }
    /// Nothing is queued or running: everything enqueued so far has taken effect. A reply is only shown while
    /// it is being written when this is true, so it never gets ahead of the commands before it.
    var isIdle: Bool { get }
    /// True after `freeze()` has been called and until `unfreeze()` (or `taskEnded()`).
    /// While frozen, newly enqueued actions are ignored and never start.
    var isFrozen: Bool { get }
    /// Freezes the executor for a model handoff: dismisses any open confirmation (marking its step
    /// `.notExecuted`), drops all waiting queued actions, lets an already-started action finish normally
    /// up to a shared 15 s deadline (marking it `.unknown` on timeout), and keeps new actions blocked
    /// until `unfreeze()`.
    func freeze() async
    /// Allows new actions to be enqueued and run again (for a successor model after handoff).
    func unfreeze()
    /// Privacy-sanitized log of steps recorded during the current task (at most 40 entries, preserving
    /// any unknown send/publish/pay/delete outcome). Reset on new task, preserved across `freeze()`.
    var stepLog: ActionStepLog { get }
    /// Explicitly resets the task's step log for a new task.
    func resetStepLog()
    /// Another AI goes on with this task: nothing the user approved for the first one counts for it. No default: an executor that
    /// forgot this would let the next AI act on an old yes.
    func modelHandedOver()
    /// A task begins. For one from an agent every command has to pass the task's gates, and nothing goes out any more after
    /// `taskEnded()`. false: this executor can't promise that, so the task must not start.
    func begin(_ kind: TaskKind) -> Bool
    /// What the commands of the agent's task sent to the system so far may have changed.
    var taskChange: TaskChange { get }
    /// Queues an action of an agent's task that the risk control has a question about. The question may only come up once the
    /// action has passed the gates before the risk.
    func enqueue(_ action: Action, askingFirst question: String)
    /// Whether the cursor is in a password field right now.
    func focusIsInPasswordField() async -> Bool
}

extension ActionExecuting {
    /// Without gates only the user's own tasks.
    public func begin(_ kind: TaskKind) -> Bool { kind == .own }
    public var taskChange: TaskChange { .unknown }
    public func enqueue(_ action: Action, askingFirst question: String) {
        enqueue(.confirm(question))
        enqueue(action)
    }
    public func focusIsInPasswordField() async -> Bool { false }
    public func enqueueInstant(_ action: Action) { enqueue(action) }
    public func taskEnded() {}
    public func taskPausedAtStepLimit() { taskEnded() }
    public var openedAppPID: Int32? { nil }
    /// Unknown: replies wait for their turn in the queue.
    public var isIdle: Bool { false }
    public var isFrozen: Bool { false }
    public func freeze() async { cancelAll() }
    public func unfreeze() {}
    public var stepLog: ActionStepLog { ActionStepLog() }
    public func resetStepLog() {}
}

/// A macOS privacy permission needed to continue a task or command.
public enum PermissionRequirement: Equatable, Sendable {
    case screenRecording
    /// Missing overall Accessibility permission (`appName == nil`) or macOS denied control of a specific app
    /// (`kAXErrorAPIDisabled` / `-25211` while overall permission is granted).
    case accessibility(appName: String?)
}

@MainActor
public protocol ActionExecutorDelegate: AnyObject {
    func executorWillPerform(_ action: Action, description: String)
    func executorDidFail(_ action: Action, error: String)
    /// For `confirm`: return true to continue. Returning false makes the executor cancel the rest of the queue.
    func executorNeedsConfirmation(_ message: String) async -> Bool
    /// The same with how the question may be approved. The executor always asks this way.
    func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool
    /// The same with structured display data built from `ConsentSnapshot` (nil for freeform/model questions).
    func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool
    /// The same with explicit question source (`.model` only for model `confirm` actions).
    func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool
    /// For `say`.
    func executorDidSay(_ text: String)
    /// Control was refused because macOS permission is missing or denied for a specific app.
    /// The task must stop immediately without retrying via another method.
    func executorDidRequirePermission(_ requirement: PermissionRequirement)
    /// Called by `freeze()` before dismissing an open confirmation prompt so the UI hides it immediately.
    func executorDidDismissConfirmation()
    /// Called whenever a step reaches its final outcome (succeeded, failed, unknown, or not executed).
    func executorDidRecordStep(_ record: ActionStepRecord)
}

extension ActionExecutorDelegate {
    /// For one that shows no button.
    public func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool {
        await executorNeedsConfirmation(message)
    }

    public func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
        await executorNeedsConfirmation(message, answer: answer)
    }

    public func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
        await executorNeedsConfirmation(message, answer: answer, prompt: prompt)
    }

    public func executorDidRequirePermission(_ requirement: PermissionRequirement) {}
    public func executorDidDismissConfirmation() {}
    public func executorDidRecordStep(_ record: ActionStepRecord) {}
}

/// The user-facing surface the agent loop reports to (the command panel).
@MainActor
public protocol AgentUI: AnyObject {
    func agentPhaseChanged(_ phase: AgentPhase)
    /// What is happening right now ("Click #12 “Send”"), nil to clear.
    func agentActivity(_ text: String?)
    /// A message for the user (`say`, prose, or a status note).
    func agentSaid(_ text: String)
    /// The text so far of a message still being written, to show right away but not to keep: the complete text
    /// follows in `agentSaid` and takes its place. nil: it will not (a stop, an error, a cut-off reply).
    func agentSaying(_ text: String?)
    func agentError(_ text: String)
    func agentConfirm(_ question: String) async -> Bool
    /// The same with how the question may be approved. The agent always asks this way.
    func agentConfirm(_ question: String, answer: ConsentAnswer) async -> Bool
    /// The same with structured display data built from `ConsentSnapshot` (nil for freeform/model questions).
    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool
    /// The same with explicit question source (`.model` only for model `confirm` actions).
    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool
    func agentMetrics(_ metrics: TurnMetrics)
    /// A new task started (the panel may clear old messages).
    func agentTaskStarted(_ instruction: String)
    /// Called when a prompt requires AI (not handled locally or by InstantCommands), but AI has not been activated yet.
    func agentNeedsAISetup(for instruction: String)
    /// The task ended with an error before this instruction was sent: keep the text, so the user can send it again.
    func agentInstructionNotSent(_ instruction: String)
    /// What was said so far belongs to a connection that is no longer used, or may not be: take it off the screen,
    /// together with any offer to send it again. Nothing the user saved or is writing is meant. `unsent`: the running
    /// task's words that never went out, if any; only those may be offered again.
    func agentConnectionChanged(unsent: String?)
    /// A task stopped because a required macOS permission is missing or macOS denied control of a specific app.
    /// `instruction` is kept in the bar field and never resumed automatically.
    func agentMissingPermission(_ requirement: PermissionRequirement, instruction: String?)
    /// Asks the user whether to hand off the task to a configured successor after a plan limit.
    /// Default implementation returns `.stop` so nothing is sent without an explicit UI card.
    func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice
    /// Live readiness update for the successor while the handover card is open.
    func agentHandoverReadinessChanged(_ state: HandoverReadinessState)
    /// Typed handover lifecycle notice (finishing step, taking over, choose on card, failure reasons).
    func agentHandoverStatus(_ notice: HandoverNotice)
    /// Reports who is currently substituting for a limited provider (and until when), or nil when none.
    func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?)
    /// Hides an open action confirmation card immediately when `freeze()` dismisses it before handover.
    func agentDismissConfirmation()
}

extension AgentUI {
    /// For one that shows no button.
    public func agentConfirm(_ question: String, answer: ConsentAnswer) async -> Bool { await agentConfirm(question) }
    public func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
        await agentConfirm(question, answer: answer)
    }
    public func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
        await agentConfirm(question, answer: answer, prompt: prompt)
    }
    public func agentSaying(_ text: String?) {}
    public func agentNeedsAISetup(for instruction: String) {}
    public func agentInstructionNotSent(_ instruction: String) {}
    public func agentConnectionChanged(unsent: String?) {}
    public func agentMissingPermission(_ requirement: PermissionRequirement, instruction: String?) {}
    public func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice { .stop }
    public func agentHandoverReadinessChanged(_ state: HandoverReadinessState) {}
    public func agentHandoverStatus(_ notice: HandoverNotice) {}
    public func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?) {}
    public func agentDismissConfirmation() {}
}

/// The model backend: a long-lived `claude -p --input-format stream-json` process.
@MainActor
public protocol ClaudeSessioning: AnyObject {
    /// Called on the main actor for every decoded stdout event.
    var eventHandler: ((ClaudeEvent) -> Void)? { get set }
    /// Called on the main actor when the process exits unexpectedly (message = last stderr lines).
    var terminationHandler: ((String?) -> Void)? { get set }
    var isRunning: Bool { get }
    /// Launch (or adopt a pre-warmed process) if not already running.
    func start() throws
    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws
    /// Interrupt the current turn (control request). A `result` event follows.
    func interrupt()
    /// Drop the conversation and continue with a fresh process (pre-warmed if possible).
    func restart(config: ClaudeLaunchConfig?) throws
    func shutdown()
    /// Whether a full `<screen>` element list sent earlier in this conversation is still in what the model
    /// reads on its next turn. A session that drops or compacts older turns to fit a budget says false while
    /// it is close to doing so; then screens go out in full instead of as change lists (`ScreenListMemory`).
    var keepsEarlierScreens: Bool { get }
    /// Whether the account behind the running conversation is, or may be, another one than it started with: there are
    /// signs of a change, or something was already sent and nothing tells whose account it is now. Asked before
    /// every message; true means that nothing may be added to the conversation.
    var accountMayHaveChanged: Bool { get }
    /// Only the signs of a change: a reply to a message already sent must not run any more.
    var accountHasChanged: Bool { get }
}

extension ClaudeSessioning {
    public var keepsEarlierScreens: Bool { true }
    public var accountMayHaveChanged: Bool { accountHasChanged }
    public var accountHasChanged: Bool { false }
}
