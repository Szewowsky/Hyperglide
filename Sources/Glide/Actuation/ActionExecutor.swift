import AppKit
import ApplicationServices
import GlideCore
import os

/// Runs the model's actions strictly in order on a single worker task.
///
/// - `enqueue` returns immediately; a worker starts when the queue was idle.
/// - `drain()` waits until the queue is empty and nothing is in flight (any number of callers).
/// - `cancelAll()` drops the queue, cancels the in-flight action (input loops stop at their next
///   step, without leaving keys or buttons pressed) and resumes all drainers.
/// - While `isPaused`, the worker waits before starting the next action.
///
/// Failures (unresolvable elements, unknown keys, failed `open`) are reported to the delegate and
/// as feedback. A failure of a command that touches the UI, or a declined confirmation (explicit
/// `confirm`, typing into a field of unknown kind, a guarded shortcut such as ⌘Q, or opening a file or
/// non-web URL), drops the rest of the queue, and later actions are dropped too until the agent loop
/// has read the feedback (`takeFeedback`) or called `cancelAll` (see `BatchDrop`): the rest of the
/// batch was planned on that command, and commands the model is still streaming can't run past the
/// user's "no".
///
/// Approvals are scoped strictly to ONE specific live effect (`ConsentSnapshot`): operation,
/// app/window/element identity, recipient, amount, subject, content, warning dialog and other
/// significant fields. Right before the effect (also after cursor glide, after waiting, and before
/// each consecutive shortcut in a compound `key` sequence), the target is re-read and verified.
/// Any change or inability to verify stops the action and drops the queue without retrying.
/// A plain model-written `confirm`, a single-word match, or an identical button label never waives
/// live consent. Redundant `.confirm` actions immediately preceding an action that will ask for
/// live consent are coalesced so the user is asked once.
///
/// The model never enters text into a password field, by `type`, `set`, character keys or a paste.
/// No approval changes that: the action stops with `ConsentStopReason.password`, which ends the task,
/// and the password is the user's step. Clicking such a field to focus it is allowed.
///
/// Glide's own windows are invisible to perception, so input acts as if they weren't there:
/// the command panel gives up keyboard focus before keys are posted, and its windows let mouse
/// events through at a pointer target (see `ActuationWindows`).
@MainActor
final class ActionExecutor: ActionExecuting {
    weak var delegate: ActionExecutorDelegate?

    var isPaused = false {
        didSet {
            // The user has taken over and may have edited a terminal line.
            if isPaused { forgetTerminalLines() } else { resumePauseWaiters() }
        }
    }

    /// Tests replace this with synthetic probes (zero real AX / NSWorkspace calls).
    var consentEnvironmentForTesting: ActuationConsentEnvironment?
    /// Tests replace input/launcher calls so zero real CGEvent or NSWorkspace.open fires.
    var inputHooksForTesting: ActuationInputHooks?

    /// Tests turn one of the rules off.
    var focusRulesForTesting: FocusRules?
    /// Called when an action is over, whichever way, also for one that was cancelled.
    var actionEndedForTesting: (() -> Void)?

    private let defaultEnvironment: ActuationConsentEnvironment
    private var env: ActuationConsentEnvironment { consentEnvironmentForTesting ?? defaultEnvironment }
    private var hooks: ActuationInputHooks { inputHooksForTesting ?? ActuationInputHooks() }

    private let resolver: any ElementResolving
    private let overlay: any OverlayPresenting
    private let settings: AppSettings
    private let input: InputController
    private let launcher: AppLauncher

    /// An action and where it came from. `instantKeyTarget` is set only for keys of the user's own instant
    /// command: the app that was in front when it was given.
    private struct QueuedAction {
        let action: Action
        let instantKeyTarget: (pid: Int32, bundle: String?)?
    }

    private var queue: [QueuedAction] = []
    private var worker: Task<Void, Never>?
    /// Bumped by `cancelAll`; a worker or action from an older generation must not report back.
    private var generation = 0
    private var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var feedback: [String] = []
    /// Drops the rest of the batch after a failure or a "no", until `takeFeedback` or `cancelAll`.
    private var batchDrop = BatchDrop()
    /// The app this batch's last `open` brought forward, for the agent loop's done check.
    private(set) var openedAppPID: Int32?
    /// Set when an `open` returned before its app came to the front: keys wait for that app (see
    /// `ensureKeyboardTarget`). It ends when the app is in front, at the next observation, when the
    /// agent loop reads the feedback (`takeFeedback`, the end of a batch or instant run), on
    /// `cancelAll` (a new generation), or after `KeyboardTarget.Hold.lifetime`.
    private var keyboardHold: KeyboardTarget.Hold?
    /// The running action's `QueuedAction.instantKeyTarget`.
    private var instantKeyTarget: (pid: Int32, bundle: String?)?
    /// The three rules about a key that may have moved the focus while the app still reports the old field.
    /// Change one value here to change a rule. Whatever they say, the focus is read after every Tab and
    /// Return, with up to `focusMoveTimeout` for it to move, and a password field is refused.
    ///
    /// The two questions are off: chat, search and table fields keep the focus all the time. The price is
    /// that an app which reports a password field only after that wait may get the first piece of text in it.
    struct FocusRules {
        /// Text after a Return in a single-line field that shows no new field asks first; off, it goes in.
        var asksAfterReturnThatKeptFocus = false
        /// Text after a Tab that shows no new field asks first; off, it goes in.
        var asksAfterTabThatKeptFocus = false
        /// An indent in an `AXTextArea` needs no question when the area shows that exactly the typed text
        /// and the Tab were inserted; off, it asks like any other Tab. Matters only with the Tab question on.
        var insertedTabNeedsNoQuestion = true
    }

    private var focusRules: FocusRules { focusRulesForTesting ?? FocusRules() }

    /// The focus just before a Tab or Return, to tell whether that key has landed.
    private struct FocusNote {
        var field: ActuationAX.FocusedField
        /// "\t" or "\n".
        var key: String
        /// The text area's state before the text that ends with this Tab, and that text's length.
        var text: ActuationAX.TextState?
        var inserted = 1
        /// The full wait for the focus to move is over; later looks take one reading.
        var hasWaited = false
    }

    /// The last Tab or Return whose effect on the focus hasn't been seen yet (see `focusForText`). It
    /// outlives the batch: it ends when a new element has the focus, a clicked text field or the target of
    /// `set` has it, text goes in, or the task ends.
    private var focusBeforeKey: FocusNote?
    /// The running action has already sent some text, to say so when it stops halfway.
    private var hasSentText = false

    /// What a key or a piece of text was judged by. `confirmPlace` looks at it again right before the event.
    private struct KeyPlace {
        var app: (pid: Int32, name: String, bundleID: String?)?
        /// Read only in a terminal, and in a browser for what may send a message. Elsewhere the app is enough.
        var focus: ActuationAX.KeyFocus?

        /// The key can choose the marked item of an open menu.
        var mayChooseMenuItem = false
        var isTerminal: Bool { RiskGate.isTerminal(bundleID: app?.bundleID) }
        /// Nil outside a browser.
        var page: FocusedPage.Kind? { focus?.page?.kind }
    }

    /// A key that may be pressed at `place`, and only there.
    private struct JudgedKey {
        var place: KeyPlace
        var isRisky = false
        /// The user's yes, still to be checked against the screen right before the key (`confirmApproval`).
        var approval: ApprovedConsent?
        /// The clipboard the user approved for a terminal.
        var clipboard: ActuationClipboard?
    }

    /// What Hyperglide typed in one terminal since the last Return there. `text` is nil once something happened to the line that
    /// it can't follow. Tabs and windows of one app differ by their element.
    private struct TerminalLine {
        let pid: Int32
        let element: AXUIElement?
        var text: String?
    }
    private var terminalLines: [TerminalLine] = []

    private static let logger = Logger(subsystem: "app.hyperglide", category: "executor")
    /// How long a single live-consent approval stays valid before it expires.
    static let approvalWindow: TimeInterval = 15
    private static let maxFeedbackItems = 20
    private static let maxWait = 15_000
    /// Half the side of the square drawn around a point target.
    private static let pointAnnotationRadius: CGFloat = 22

    private static let clickSettle: Duration = .milliseconds(35)
    private static let keySettle: Duration = .milliseconds(15)
    /// After a key that brings another app, window or tab forward, before the next key is judged.
    private static let switchSettle: Duration = .milliseconds(250)
    private static let typeSettle: Duration = .milliseconds(10)
    /// Before reading a web chat for a question: browsers report text typed just now a little later.
    private static let chatSettle: Duration = .milliseconds(150)
    /// After the command panel gives keyboard focus back, before keys are posted.
    private static let focusSettle: Duration = .milliseconds(40)
    /// Around a pointer action whose target was under one of Glide's windows.
    private static let passThroughSettle: Duration = .milliseconds(15)
    /// Polling for focus to move after a Tab or Return, and the longest wait for it.
    private static let focusPoll: Duration = .milliseconds(15)
    private static let focusMoveTimeout: Duration = .milliseconds(250)
    /// Polling for focus to land after `set` clicks its target or after ⌘L, and the longest wait.
    private static let focusLandPoll: Duration = .milliseconds(25)
    private static let focusLandTimeout: Duration = .milliseconds(250)
    /// Polling for a held app to come to the front before keys are sent, and the longest wait.
    private static let keyboardTargetPoll: Duration = .milliseconds(25)
    private static let keyboardTargetTimeout: Duration = .milliseconds(500)

    init(resolver: any ElementResolving, overlay: any OverlayPresenting, settings: AppSettings,
         input: InputController = InputController(), launcher: AppLauncher = AppLauncher(), prewarmLauncher: Bool = true,
         consentEnvironment: ActuationConsentEnvironment = .live) {
        self.resolver = resolver
        self.overlay = overlay
        self.settings = settings
        self.input = input
        self.launcher = launcher
        self.defaultEnvironment = consentEnvironment
        if prewarmLauncher { launcher.prewarm() }
    }

    // MARK: - ActionExecuting

    func enqueueInstant(_ action: Action) {
        guard case .key = action else { return enqueue(action) }
        let app = env.frontmostApp()
        enqueue(action, instantKeyTarget: (app?.pid ?? env.ownPID(), app?.bundleID))
    }

    private func checkInstantKeyTarget() throws {
        guard let target = instantKeyTarget else { return }
        let app = env.frontmostApp()
        switch KeyboardTarget.liveAppMatch(expectedPID: target.pid, expectedBundle: target.bundle,
                                          frontPID: app?.pid, frontBundle: app?.bundleID, ownPID: env.ownPID()) {
        case .match: return
        case .changed: throw ExecutorError.consentStopped(.changed)
        case .unverifiable: throw ExecutorError.consentStopped(.unverifiable)
        }
    }

    func enqueue(_ action: Action) {
        enqueue(action, instantKeyTarget: nil)
    }

    private func enqueue(_ action: Action, instantKeyTarget: (pid: Int32, bundle: String?)?) {
        guard !action.isControl else { return }
        if batchDrop.isDropping {
            batchDrop.drop(action)
            Self.logger.info("Dropped \(action.actuationKind, privacy: .public) after a failed or declined command")
            return
        }
        queue.append(QueuedAction(action: action, instantKeyTarget: instantKeyTarget))
        startWorkerIfNeeded()
    }

    func drain() async {
        guard isBusy else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !isBusy {
                    continuation.resume()
                } else {
                    drainWaiters[id] = continuation
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.resumeDrainWaiter(id) }
        }
    }

    func cancelAll() {
        instantKeyTarget = nil
        generation &+= 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        batchDrop = BatchDrop()
        openedAppPID = nil
        resumePauseWaiters() // a paused (now stale) worker wakes up and exits
        resumeDrainWaiters()
    }

    func takeFeedback() -> [String] {
        var items = feedback
        if let note = batchDrop.takeNote() { items.append(note) }
        feedback.removeAll()
        keyboardHold = nil // the batch is over; the next one starts from a fresh look
        openedAppPID = nil
        return items
    }

    func taskEnded() {
        focusBeforeKey = nil
        forgetTerminalLines() // the user may use the terminal before the next task
    }

    // MARK: - Queue

    private var isBusy: Bool { worker != nil || !queue.isEmpty }
    var isIdle: Bool { !isBusy }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        let generation = generation
        worker = Task { [weak self] in
            await self?.runQueue(generation: generation)
        }
    }

    private func runQueue(generation gen: Int) async {
        while gen == generation, !Task.isCancelled {
            if isPaused {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    pauseWaiters.append(continuation)
                }
                continue
            }
            guard !queue.isEmpty else { break }
            let next = queue.removeFirst()
            instantKeyTarget = next.instantKeyTarget
            await perform(next.action, byUser: next.instantKeyTarget != nil, generation: gen)
        }
        // After cancelAll, the new generation owns `worker` and the drainers were already resumed.
        guard gen == generation else { return }
        instantKeyTarget = nil
        worker = nil
        resumeDrainWaiters()
    }

    private func resumeDrainWaiters() {
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }

    private func resumeDrainWaiter(_ id: UUID) {
        drainWaiters.removeValue(forKey: id)?.resume()
    }

    private func resumePauseWaiters() {
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func addFeedback(_ text: String) {
        feedback.append(text)
        if feedback.count > Self.maxFeedbackItems {
            feedback.removeFirst(feedback.count - Self.maxFeedbackItems)
        }
    }

    // MARK: - Performing

    /// A model's `confirm` that was left to the next action's own question, until one of them is asked.
    private var owedQuestion: (generation: Int, message: String, answer: ConsentAnswer)?

    private enum ExecutorError: Error {
        /// Reported to the delegate and fed back to the model.
        case failed(String)
        /// The user said no: feed back and drop the rest of the queue.
        case declined(String)
        /// Target changed or could not be verified: stop action & queue without retrying or leaking data.
        case consentStopped(ConsentStopReason)
        /// macOS Accessibility permission is missing or macOS denied control of a specific app (`apiDisabled`).
        /// Stops the task immediately without feeding a retryable error back to the model.
        case missingPermission(PermissionRequirement)
    }

    /// `verify` found a button or field disabled; `resolveEnabled` gives it a moment before refusing.
    private struct DisabledTarget: Error {
        let message: String
    }

    /// Where an action lands on screen.
    private struct ResolvedTarget {
        var point: CGPoint
        var element: ResolvedElement?
    }

    private struct ApprovedConsent {
        let snapshot: ConsentSnapshot
        let request: ConsentCaptureRequest
        let approvedAt: TimeInterval
        /// What the key would press, as the question named it.
        let keyTarget: KeyTarget?
    }

    private typealias KeyTarget = (key: String, target: LiveKeyCheck.Target)

    /// `byUser`: the user's own instant command, not the model's action.
    private func perform(_ action: Action, byUser: Bool, generation gen: Int) async {
        let started = ContinuousClock.now
        let owed = owedQuestion?.generation
        defer { if owed != nil, owedQuestion?.generation == owed { owedQuestion = nil } } // it was left to this action only
        hasSentText = false
        let outcome: String
        do {
            try await execute(action, byUser: byUser, generation: gen)
            outcome = "done"
        } catch ExecutorError.failed(let reason) {
            outcome = "failed"
            if gen == generation {
                let message = [reason, partialTextNote].compactMap { $0 }.joined(separator: "\n")
                addFeedback(message)
                if BatchDrop.failureDropsRest(action) {
                    batchDrop.start(.failed(action.shortDescription), dropping: queue.map(\.action))
                    queue.removeAll()
                }
                delegate?.executorDidFail(action, error: message)
                // The message can carry an `open` target (a URL or search text): keep it out of the
                // persisted log.
                Self.logger.error("\(action.actuationKind, privacy: .public) failed: \(message, privacy: .private)")
            }
        } catch ExecutorError.declined(_) {
            outcome = "declined"
            if gen == generation {
                addFeedback("User declined")
                if let partialTextNote { addFeedback(partialTextNote) }
                batchDrop.start(.declined, dropping: queue.map(\.action))
                queue.removeAll()
                Self.logger.info("\(action.actuationKind, privacy: .public) declined")
            }
        } catch ExecutorError.consentStopped(let reason) {
            outcome = "consent_stopped"
            if gen == generation {
                let safeMessage = [ConsentGuard.stopMessage(for: reason), partialTextNote].compactMap { $0 }.joined(separator: "\n")
                addFeedback(safeMessage)
                batchDrop.start(.declined, dropping: queue.map(\.action))
                queue.removeAll()
                delegate?.executorDidFail(action, error: safeMessage)
                Self.logger.error("\(action.actuationKind, privacy: .public) consent_stopped reason=\(reason.rawValue, privacy: .public)")
            }
        } catch ExecutorError.missingPermission(let requirement) {
            outcome = "missing_permission"
            if gen == generation {
                batchDrop.start(.declined, dropping: queue.map(\.action))
                queue.removeAll()
                delegate?.executorDidRequirePermission(requirement)
                Self.logger.info("\(action.actuationKind, privacy: .public) stopped: missing permission")
            }
        } catch {
            outcome = "cancelled"
        }
        let elapsed = (ContinuousClock.now - started).actuationMilliseconds
        Self.logger.debug("\(action.actuationKind, privacy: .public) \(outcome, privacy: .public) in \(elapsed, format: .fixed(precision: 1)) ms")
        actionEndedForTesting?()
    }

    /// Said when an action stops after it has sent some text. Nothing is taken back: by then the app or
    /// the user may have changed the field.
    private var partialTextNote: String? {
        hasSentText ? L10n.tr("executor.partial_text") : nil
    }

    /// Throws once this action was stopped. Called right after an `await`, before anything the next task
    /// also uses is changed.
    private func checkCurrent(_ gen: Int) throws {
        try Task.checkCancellation()
        guard gen == generation else { throw CancellationError() }
    }

    /// Stops before any pointer or keyboard event when overall Accessibility permission is off.
    private func requireGeneralAccessibility() throws {
        guard env.isAccessibilityTrusted() else {
            throw ExecutorError.missingPermission(.accessibility(appName: nil))
        }
    }

    /// On macOS 27.3+, checks whether macOS denied Accessibility control for `pid`.
    /// On macOS 27.0-27.2, per-app denial does not exist and this returns `false` without any AX call.
    private func isAppDenied(pid: pid_t) async -> Bool {
        guard env.osVersion().hasPerAppAccessibilityScope, pid > 0, pid != env.ownPID() else { return false }
        if await env.isAppControlDenied(pid) { return true }
        if let obs = resolver.lastObservation, obs.pid == pid, obs.accessibilityDeniedForApp != nil {
            return true
        }
        return false
    }

    /// Stops before any pointer or keyboard event when Accessibility permission is off or (on macOS 27.3+ only)
    /// macOS explicitly refused control of the actual target app (`AXError.apiDisabled`).
    /// Re-checks `checkCurrent(gen)` after the async probe so Stop mid-probe never emits any input.
    private func requireControlAccess(
        targetPID: pid_t? = nil,
        point: CGPoint? = nil,
        targetAppName: String? = nil,
        generation gen: Int
    ) async throws {
        try requireGeneralAccessibility()
        guard env.osVersion().hasPerAppAccessibilityScope else { return }
        let front = env.frontmostApp()
        let resolvedPID: pid_t? = targetPID
            ?? point.flatMap { env.windowOwners($0)?.last }
            ?? front?.pid
        let resolvedName: String? = targetAppName
            ?? (resolvedPID == resolver.lastObservation?.pid
                ? (resolver.lastObservation?.accessibilityDeniedForApp ?? resolver.lastObservation?.appName)
                : nil)
            ?? (resolvedPID == front?.pid ? front?.name : nil)
            ?? resolvedPID.flatMap { $0 > 0 ? NSRunningApplication(processIdentifier: $0)?.localizedName : nil }
        if let pid = resolvedPID, pid > 0, pid != env.ownPID() {
            let denied = await env.isAppControlDenied(pid)
            try checkCurrent(gen)
            if denied {
                throw ExecutorError.missingPermission(.accessibility(appName: resolvedName))
            }
            if let obs = resolver.lastObservation, obs.pid == pid, let deniedApp = obs.accessibilityDeniedForApp {
                throw ExecutorError.missingPermission(.accessibility(appName: deniedApp))
            }
        }
    }

    private func execute(_ action: Action, byUser: Bool, generation gen: Int) async throws {
        switch action {
        case let .click(target, button, count, modifiers):
            try requireGeneralAccessibility()
            let mods = modifiers.isEmpty ? "" : L10n.format("executor.activity.with_mods", KeyCombo(modifiers: modifiers, key: "").displayName)
            try announce(action, L10n.format("executor.activity.click_format", Self.clickVerb(button: button, count: count), phrase(for: target), mods))
            let resolved = try await resolveEnabled(target)
            try await requireControlAccess(targetPID: resolved.element?.pid, point: resolved.point, generation: gen)
            try await click(resolved, target: target, button: button, count: count, modifiers: modifiers, generation: gen)

        case .move(let target):
            try requireGeneralAccessibility()
            try announce(action, L10n.format("executor.activity.move", phrase(for: target)))
            let resolved = try resolve(target)
            try await requireControlAccess(targetPID: resolved.element?.pid, point: resolved.point, generation: gen)
            let point = resolved.point
            try await withPointerPassThrough(at: [point]) {
                await glide(to: point)
            }

        case let .drag(from, to):
            try requireGeneralAccessibility()
            try announce(action, L10n.format("executor.activity.drag", phrase(for: from), phrase(for: to)))
            let start = try resolve(from)
            let end = try resolve(to)
            try await requireControlAccess(targetPID: start.element?.pid, point: start.point, generation: gen)
            try await requireControlAccess(targetPID: end.element?.pid, point: end.point, generation: gen)
            // Moving a slider or a window drops nothing, so what is under the end point doesn't matter.
            let grip = try await refuseMenuDrag(from: start, target: from)
            var dropsOnTrash = false
            var release = ClickRisk()
            var drop: DropLook?
            if grip == nil {
                dropsOnTrash = await isTrashDrop(end)
                release = await liveClickRisk(for: end, originalTarget: to, button: .left)
                drop = await lookAtDrop(end, target: to)
            }
            if drop?.risk == "trash" { dropsOnTrash = true }
            if let terminal = drop?.terminal { try await requireSelecting(from: start, in: terminal) }
            let isRisky = dropsOnTrash || release.isRisky || drop?.isRisky == true
            let landing = drop?.landing.flatMap { $0.info.label.isEmpty || drop?.risk == "menu" ? nil : $0 }
            let landingOperation = landing.map { RiskGate.classifyOperation(label: $0.info.label) } ?? .drag
            var approved: ApprovedConsent?
            /// What the question said would be dragged. A list may be sorted anew while it is up.
            var carried: ActuationAX.HitElement?
            if ConsentGuard.shouldConfirm(action: action, isRisky: isRisky, confirmEveryChange: settings.confirmEveryChange) {
                let targetID: Int?
                if case let .element(id) = to { targetID = id } else { targetID = nil }
                carried = await env.hitElement(start.point)
                let source = start.element == nil ? carried.flatMap { $0.info.label.isEmpty ? nil : "“\($0.info.label.truncatedForDisplay(32))”" } : nil
                let request = ConsentCaptureRequest(
                    operation: dropsOnTrash ? .delete : (release.isRisky ? release.operation : landingOperation),
                    operationDetail: (source ?? phrase(for: from)) + " → "
                        + (landing.map { "“\($0.info.label.truncatedForDisplay(32))”" } ?? phrase(for: to)),
                    rawOperationPayload: "drag:\(phrase(for: from))->\(phrase(for: to))",
                    isRisky: isRisky,
                    salt: ConsentGuard.newSalt(),
                    elementID: targetID,
                    axElement: end.element?.axElement ?? landing?.element,
                    point: end.element?.axElement == nil && landing == nil ? end.point : nil,
                    allowMissingWindow: dropsOnTrash
                )
                approved = try await requestLiveConsent(request, generation: gen, recheck: {
                    guard let drop else { return }
                    try await self.requireSameRisk(release, for: end, originalTarget: to, button: .left)
                    try await self.confirmDrop(end, target: to, isStill: drop, isReleasing: false)
                }) { snapshot in
                    dropsOnTrash ? .trash : .pressing(landing?.info ?? release.target, operation: request.operation, snapshot: snapshot)
                }
            }
            try await askOwedQuestion(gen)
            try await withPointerPassThrough(at: [start.point, end.point]) {
                await glide(to: start.point)
                try Task.checkCancellation()
                if let approved {
                    try await verifyLiveConsent(approved, generation: gen)
                    if let carried {
                        guard let now = await env.hitElement(start.point) else { throw ExecutorError.consentStopped(.unverifiable) }
                        // A slider's label may include elapsed time and change while dragging the same control.
                        guard CFEqual(now.element, carried.element), grip != nil || now.info.label == carried.info.label else { throw ExecutorError.consentStopped(.changed) }
                    }
                }
                // Right before the button goes down: both ends are where they were, and still what they were.
                let gripNow = try await refuseMenuDrag(from: start, target: from)
                if let terminal = drop?.terminal { try await requireSelecting(from: start, in: terminal) }
                if let drop {
                    try await confirmDrop(end, target: to, isStill: drop, isReleasing: false)
                } else if gripNow != grip {
                    throw ExecutorError.consentStopped(.changed) // it would carry something after all
                }
                for (target, old) in [(from, start), (to, end)] {
                    guard let now = try? resolve(target), now.point == old.point else { throw ExecutorError.consentStopped(.changed) }
                }
                try Task.checkCancellation()
                let duration = max(0.2, settings.mouseSpeed.glideDuration * 1.5)
                overlay.moveAgentCursor(to: end.point, duration: duration)
                var stop: Error?
                await dragInput(from: start.point, to: end.point, duration: duration) {
                    do {
                        try Task.checkCancellation()
                        if isRisky, let approved { try await self.verifyLiveConsent(approved, generation: gen) }
                        // Last, because reading the consent takes a while and something may cover the target meanwhile.
                        if let drop { try await self.confirmDrop(end, target: to, isStill: drop, isReleasing: true) }
                        try Task.checkCancellation()
                        return end.point
                    } catch {
                        stop = error
                        return await self.harmlessPoint(near: start.point, selectingIn: drop?.terminal)
                    }
                }
                breakTerminalLines(ofApp: env.frontmostApp()?.pid)
                if let stop { throw stop }
                await settle(Self.clickSettle)
            }

        case let .scroll(target, dx, dy):
            try requireGeneralAccessibility()
            let scrollBase = Self.scrollDescription(dx: dx, dy: dy)
            try announce(action, target.map { L10n.format("executor.activity.scroll_in", scrollBase, phrase(for: $0)) } ?? scrollBase)
            let resolvedTarget = try target.map { try resolve($0) }
            let point = resolvedTarget?.point
            let accessPoint = point ?? currentMouseLocation()
            try await requireControlAccess(targetPID: resolvedTarget?.element?.pid, point: accessPoint, generation: gen)
            var approved: ApprovedConsent?
            if ConsentGuard.shouldConfirm(action: action, isRisky: false, confirmEveryChange: settings.confirmEveryChange) {
                let targetID: Int?
                if case let .element(id)? = target { targetID = id } else { targetID = nil }
                let request = ConsentCaptureRequest(
                    operation: .scroll,
                    operationDetail: scrollBase,
                    rawOperationPayload: "scroll:\(dx),\(dy)|\(target?.shortDescription ?? "cursor")",
                    isRisky: false,
                    salt: ConsentGuard.newSalt(),
                    elementID: targetID,
                    axElement: resolvedTarget?.element?.axElement,
                    point: resolvedTarget?.element?.axElement == nil ? point : nil
                )
                approved = try await requestLiveConsent(request, generation: gen) { _ in .plain }
            }
            // Without a target the wheel event goes wherever the pointer is, which may be the panel
            // the user just clicked into.
            try await withPointerPassThrough(at: [point ?? currentMouseLocation()]) {
                if let point {
                    await glide(to: point)
                    try Task.checkCancellation()
                }
                if let approved {
                    try await verifyLiveConsent(approved, generation: gen)
                }
                await scrollInput(at: point, dx: dx, dy: dy)
            }

        case .type(let text):
            try requireGeneralAccessibility()
            await prepareKeyboard()
            try await ensureKeyboardTarget()
            try await requireControlAccess(generation: gen)
            try refuseControlCharacters(in: text, bundleID: env.frontmostApp()?.bundleID)
            let field = try await focusForText(generation: gen)
            try refusePassword(field)
            try announce(action, Self.typeDescription(Self.firstPart(of: text), into: field))
            try await typeGuarded(text, firstField: field, action: action, approvedSet: nil, generation: gen)

        case let .set(target, text):
            try requireGeneralAccessibility()
            if case let .element(id) = target, let resolved = resolver.resolve(elementID: id) {
                let f = resolved.info.frame
                try await requireControlAccess(targetPID: resolved.pid, point: CGPoint(x: f.midX, y: f.midY), generation: gen)
            } else if case let .point(canvasPoint) = target {
                let point = resolver.currentCanvas.toScreen(canvasPoint)
                try await requireControlAccess(point: point, generation: gen)
            } else {
                try await requireControlAccess(generation: gen)
            }
            try await set(target, to: text, action: action, generation: gen)

        case .key(let combos):
            try requireGeneralAccessibility()
            try await requireControlAccess(generation: gen)
            let unknown = unknownKeys(in: combos)
            try announce(action, try await keyDescription(combos, areKnown: unknown.isEmpty, generation: gen))
            guard unknown.isEmpty else {
                throw ExecutorError.failed("unknown key " + unknown.map { "\"\($0)\"" }.joined(separator: ", "))
            }
            try await pressCheckingLiveTargets(combos, byUser: byUser, generation: gen)
            await settle(Self.keySettle)
            try Task.checkCancellation()

        case .open(let target):
            try announce(action, L10n.format("executor.activity.open", target.truncatedForDisplay(48)))
            // While keys are held for another app (or Accessibility is missing/denied for the browser on 27.3+),
            // no keys: the page opens through the launcher so opening apps and URLs works without clicking permission.
            if let url = AppLauncher.webURL(for: target), activeKeyboardHold() == nil,
               env.isAccessibilityTrusted(),
               let browser = frontmostBrowser() {
                let browserDenied = await isAppDenied(pid: browser.pid)
                try checkCurrent(gen)
                if !browserDenied {
                    var approvedOpen: ApprovedConsent?
                    if ConsentGuard.shouldConfirm(action: action, isRisky: false, confirmEveryChange: settings.confirmEveryChange) {
                        let detail = L10n.format("risk.consent.open_current_tab", url.absoluteString.truncatedForDisplay(100))
                        let request = ConsentCaptureRequest(
                            operation: .open,
                            operationDetail: detail,
                            rawOperationPayload: "open-tab:\(url.absoluteString)",
                            isRisky: false,
                            salt: ConsentGuard.newSalt(),
                            expectedApp: (pid: browser.pid, name: browser.name, bundleID: env.frontmostApp()?.bundleID)
                        )
                        approvedOpen = try await requestLiveConsent(request, generation: gen) { _ in .open }
                    }
                    if let approvedOpen {
                        try await verifyOpenTarget(approvedOpen, expectedBrowserPID: browser.pid, generation: gen)
                    }
                    // Same tab, like typing in the address bar: "open YouTube" then "play a video"
                    // must not leave the user with two YouTube tabs.
                    if try await openInCurrentTab(url, in: browser, generation: gen) {
                        try Task.checkCancellation() // a Stop during the last settle: no feedback for the next task
                        addFeedback("opened \(url.absoluteString.truncatedForDisplay(80)) in the current \(browser.name) tab")
                        break
                    }
                    if approvedOpen != nil { throw ExecutorError.consentStopped(.changed) }
                    let result = try await launcherResult {
                        try await self.openWebPage(url, in: browser)
                    }
                    adoptOpenResult(result, note: "the address bar didn't take focus, so it opened in a new tab",
                                    generation: gen)
                    break
                }
            }
            var preapproved = false
            let runsCode = AppLauncher.runsCode(target)
            // The yes to a plain Open is none to running a script the file has become since.
            func requireSameFile() throws {
                guard runsCode || !AppLauncher.runsCode(target) else { throw ExecutorError.consentStopped(.changed) }
            }
            if ConsentGuard.shouldConfirm(action: action, isRisky: false, confirmEveryChange: settings.confirmEveryChange) {
                let request = ConsentCaptureRequest(
                    operation: .open,
                    operationDetail: target.truncatedForDisplay(100),
                    rawOperationPayload: "open:\(target)",
                    isRisky: false,
                    salt: ConsentGuard.newSalt(),
                    allowMissingWindow: true
                )
                let approved = try await requestLiveConsent(request, generation: gen) { _ in .opening(runsCode: runsCode) }
                try await verifyLiveConsent(approved, generation: gen)
                try requireSameFile()
                preapproved = true
            }
            let result = try await launcherResult {
                try await self.openTarget(target) { prompt in
                    if preapproved {
                        preapproved = false
                        try requireSameFile()
                        return
                    }
                    let request = ConsentCaptureRequest(
                        operation: .open,
                        operationDetail: prompt.truncatedForDisplay(120),
                        rawOperationPayload: "open-prompt:\(target)|\(prompt)",
                        isRisky: true,
                        salt: ConsentGuard.newSalt(),
                        allowMissingWindow: true
                    )
                    let approved = try await self.requestLiveConsent(request, generation: gen) { _ in .opening(runsCode: runsCode) }
                    try await self.verifyLiveConsent(approved, generation: gen)
                    try requireSameFile()
                }
            }
            adoptOpenResult(result, note: nil, generation: gen)

        case .wait(let milliseconds):
            try announce(action, action.uiActivityDescription)
            try await Task.sleep(for: .milliseconds(min(max(milliseconds, 0), Self.maxWait)))

        case .say(let text):
            try announce(action, text.truncatedForDisplay(60))
            delegate?.executorDidSay(text)

        case .annotate(let annotation):
            try announce(action, action.uiActivityDescription)
            overlay.showAnnotation(try resolveAnnotation(annotation))

        case .clearAnnotations:
            try announce(action, action.uiActivityDescription)
            overlay.clearAnnotations()

        case .confirm(let message):
            try announce(action, action.uiActivityDescription)
            // Avoid double-prompting when the very next queued action is guaranteed to ask with
            // full live-target details. A plain model confirm never waives live consent either way.
            let next = queue.first?.action
            let answer = ConsentAnswer.question(message, before: next, screen: resolver.lastObservation, runsInTerminal: mayRunInTerminal())
            if shouldCoalesceConfirm(withNext: next) {
                Self.logger.debug("Coalescing confirm into next action's live consent check")
                owedQuestion = (gen, message, answer)
                return
            }
            try await askUser(message, answer: answer, source: .model, generation: gen)

        case .look, .done:
            return // handled by the agent loop
        }
    }

    /// Throws when the delegate cancelled the queue in answer: the action must not happen then.
    private func announce(_ action: Action, _ description: String) throws {
        delegate?.executorWillPerform(action, description: description)
        try Task.checkCancellation()
    }

    // MARK: - Pointer actions

    private func click(_ target: ResolvedTarget, target originalTarget: Target, button: MouseButton,
                       count: Int, modifiers: [KeyModifier], generation gen: Int) async throws {
        var approved: ApprovedConsent?
        let action = Action.click(originalTarget, button: button, count: count, modifiers: modifiers)
        let riskInfo = await liveClickRisk(for: target, originalTarget: originalTarget, button: button)
        var seen = ClickLook(isRisky: riskInfo.isRisky, hit: riskInfo.hit)
        if let element = target.element {
            seen.risks = Set([clickRisk(element.info), riskInfo.isRisky ? riskInfo.operation.rawValue : nil].compactMap { $0 })
            if riskInfo.isRisky, riskInfo.operation == .submit { seen.risks.insert("warning") }
        } else {
            if button != .left { seen.hit = await env.hitElement(target.point) }
            seen.frontPID = env.frontmostApp()?.pid
        }
        try await refuseTerminalPaste(target, hit: seen.hit, button: button)
        if ConsentGuard.shouldConfirm(action: action, isRisky: riskInfo.isRisky, confirmEveryChange: settings.confirmEveryChange) {
            guard count == 1 else { throw ExecutorError.consentStopped(.unverifiable) }
            let elementID: Int?
            if case let .element(id) = originalTarget { elementID = id } else { elementID = nil }
            let request = ConsentCaptureRequest(
                operation: riskInfo.operation,
                operationDetail: riskInfo.enclosing.map { "“\($0.info.label.truncatedForDisplay(32))”" },
                rawOperationPayload: "click:\(button.rawValue)|\(count)|\(modifiers.map(\.rawValue).sorted().joined(separator: "+"))|\(originalTarget.shortDescription)",
                isRisky: riskInfo.isRisky,
                salt: ConsentGuard.newSalt(),
                elementID: elementID,
                axElement: target.element?.axElement ?? riskInfo.enclosing?.element,
                point: target.element?.axElement == nil && riskInfo.enclosing == nil ? target.point : nil
            )
            approved = try await requestLiveConsent(request, generation: gen, recheck: {
                try await self.requireSameRisk(riskInfo, for: target, originalTarget: originalTarget, button: button)
            }) { snapshot in
                .pressing(riskInfo.target, operation: riskInfo.operation, isPlain: button == .left && modifiers.isEmpty, snapshot: snapshot)
            }
        }
        try await askOwedQuestion(gen)

        try await withPointerPassThrough(at: [target.point]) {
            await glide(to: target.point)
            try Task.checkCancellation()

            if let approved {
                try await verifyLiveConsent(approved, generation: gen)
            }
            try verifyClickPoint(originalTarget, resolved: target, requireHit: approved != nil)

            // Menu items respond reliably to AXPress (no hover/timing issues); fall back to clicking. The press goes to the
            // element that was just checked, whatever is under the point.
            if button == .left, count == 1, modifiers.isEmpty,
               let element = target.element, let axElement = element.axElement,
               element.info.isMenuBarItem || element.info.role == "AXMenuItem" || element.info.role == "AXMenuBarItem" {
                try await refuseTerminalPaste(target, hit: nil, button: button)
                forgetTerminalLines() // before the press: one that times out or is stopped may still have worked
                let outcome = await ActuationAX.press(axElement)
                try Task.checkCancellation()
                if outcome == .performed {
                    overlay.showClickRipple(at: target.point)
                    await settle(Self.clickSettle)
                    try await settleNoteAfterClick(on: target, button: button, modifiers: modifiers, generation: gen)
                    return
                }
            }

            seen.isWhole = seen.hit.map { !$0.missesControls } ?? false
            // Last, because reading the consent takes a while and moving the pointer can bring up a button.
            var answered = try await confirmClick(target, button: button, isStill: &seen)
            var stop: Error?
            await clickInput(at: target.point, button: button, count: count, modifiers: modifiers) {
                do {
                    // Nothing else has checked a named element since the click before this one.
                    let answers = try await self.confirmClick(target, button: button, isStill: &seen)
                    guard answers || !answered else { throw ExecutorError.consentStopped(.unverifiable) }
                    answered = answers
                    return true
                } catch {
                    stop = error
                    return false
                }
            }
            breakTerminalLines(ofApp: env.frontmostApp()?.pid)
            if let stop { throw stop }
            try Task.checkCancellation() // a click cut short by a Stop shows no ripple
            overlay.showClickRipple(at: target.point)
            await settle(Self.clickSettle)
            try await settleNoteAfterClick(on: target, button: button, modifiers: modifiers, generation: gen)
        }
    }

    /// A click settles an earlier Tab or Return only when it was a plain left click on a text field and that
    /// field has the focus. After any other click the next text still waits for the key to land.
    private func settleNoteAfterClick(on target: ResolvedTarget, button: MouseButton, modifiers: [KeyModifier],
                                      generation gen: Int) async throws {
        guard focusBeforeKey != nil, button == .left, modifiers.isEmpty else { return }
        var clicked = target.element?.axElement
        var role = target.element?.info.role
        if target.element == nil, let hit = await env.hitElement(target.point) {
            clicked = hit.element
            role = hit.info.role
        }
        guard let clicked, let role, UIElementInfo.textInputRoles.contains(role) else { return }
        let field = await env.focusedField()
        let relation = await env.focusRelation(field.element, clicked)
        try checkCurrent(gen)
        if SetFocusCheck.focusLanded(focusedRole: field.role, relation: relation) { focusBeforeKey = nil }
    }

    private func verifyClickPoint(_ target: Target, resolved: ResolvedTarget, requireHit: Bool) throws {
        guard case .element = target else { return }
        guard let current = try? resolve(target, requireEnabled: true), current.point == resolved.point else {
            throw ExecutorError.consentStopped(.changed)
        }
        if requireHit, let element = resolved.element?.axElement, !env.hits(element, resolved.point) {
            throw ExecutorError.consentStopped(.changed)
        }
    }

    /// What a click was judged by before the pointer moved. The handles are kept only for one click.
    private struct ClickLook {
        /// The user was asked about it.
        var isRisky: Bool
        /// What was at the coordinates; always nil for a named element.
        var hit: ActuationAX.HitElement?
        /// The buttons around the point could be read, so they have to be readable at the next look, too.
        var isWhole = false
        /// The risks already known about a named element (`clickRisk`).
        var risks: Set<String> = []
        var frontPID: pid_t?
    }

    /// What a click on `info` sets off, or nil. Unlike a drop, a click on a row or a text that mentions the Trash is harmless,
    /// and so is opening a menu.
    private func clickRisk(_ info: UIElementInfo) -> String? {
        if let label = RiskGate.riskyLabel(info) { return RiskGate.classifyOperation(label: label).rawValue }
        if RiskGate.confirmsWarning(info, in: resolver.lastObservation) != nil { return "warning" }
        if info.role == "AXMenuItem" { return "menu" }
        let isNamedAfterIt = ["AXDockItem", "AXButton", "AXMenuButton"].contains(info.role) && RiskGate.words(info.label).count <= 5
        return isNamedAfterIt && RiskGate.isTrash(info.label) ? "trash" : nil
    }

    /// Like `riskyLanding`, for a click. An item of a submenu comes before the item that opened it.
    private func clickLanding(_ hit: ActuationAX.HitElement) -> (control: ActuationAX.HitElement.Control, risk: String)? {
        for control in [.init(element: hit.element, info: hit.info)] + hit.controls {
            if let risk = clickRisk(control.info) { return (control, risk) }
        }
        return nil
    }

    /// The last look right before the button goes down, one hit test. Stops when the click would land on something risky that
    /// wasn't there, or wasn't risky, when the target was judged. Any harmless change passes, and so does an app that was
    /// unreadable all along. Returns whether the app said what is at the point.
    private func confirmClick(_ target: ResolvedTarget, button: MouseButton, isStill before: inout ClickLook) async throws -> Bool {
        var hit = await env.hitElement(target.point)
        if hit == nil ? before.hit != nil : hit?.missesControls == true && before.isWhole {
            hit = await env.hitElement(target.point) // a slow app gets one more try
        }
        try Task.checkCancellation()
        guard let hit else {
            // A Paste in a menu may cover it.
            if isTerminal(nil, at: target.point) || target.element.map({ isTerminal($0.pid) }) == true
                || (button == .middle && isOwnerUnknown(at: target.point, hit: nil)) { throw ExecutorError.consentStopped(.unverifiable) }
            if target.element != nil { return false } // `verifyClickPoint` has just checked it, as far as it can be read
            guard before.hit == nil, !before.isRisky else { throw ExecutorError.consentStopped(.unverifiable) }
            guard env.frontmostApp()?.pid == before.frontPID else { throw ExecutorError.consentStopped(.changed) }
            return false
        }
        try await refuseTerminalPaste(target, hit: hit, button: button)
        let now = clickLanding(hit)
        // What came up may be a button whose icon is all that can be read yet.
        if before.isWhole, hit.missesControls, now == nil { throw ExecutorError.consentStopped(.unverifiable) }
        if !hit.missesControls { before.isWhole = true }
        if let named = target.element {
            guard let now else { return true }
            // Only the named element, with a risk that was known. `verifyClickPoint` has compared its label.
            let isNamed: Bool
            if let axElement = named.axElement {
                // Some apps nest one button in two elements: the inner one counts when it says the same.
                let outer = hit.controls.first { CFEqual($0.element, axElement) }
                isNamed = CFEqual(now.control.element, axElement)
                    || outer.map { $0.info.label == now.control.info.label && clickRisk($0.info) == now.risk } == true
            } else {
                isNamed = now.control.info.role == named.info.role && now.control.info.label == named.info.label
            }
            guard isNamed, button != .left || before.risks.contains(now.risk) else { throw ExecutorError.consentStopped(.changed) }
            return true
        }
        let was = before.hit.flatMap(clickLanding)
        guard let now else {
            // The yes was for a button that is gone, or can't be seen any more.
            if before.isRisky, was != nil { throw ExecutorError.consentStopped(hit.missesControls ? .unverifiable : .changed) }
            return true
        }
        // Apps rebuild an open menu, so its item is known by its name.
        guard let was, was.risk == now.risk, CFEqual(was.control.element, now.control.element) || now.risk == "menu",
              now.risk != "menu" || was.control.info.label == now.control.info.label
        else { throw ExecutorError.consentStopped(.changed) }
        return true
    }

    /// In a terminal, a paste may run its lines at once. ⌘V asks first and shows the clipboard; a Paste in a menu and the middle
    /// button, which pastes the selection there, would go around that question, so they are refused.
    /// Asked when the click is judged and again right before it. `hit`: what is at the point, when that was read.
    private func refuseTerminalPaste(_ target: ResolvedTarget, hit: ActuationAX.HitElement?, button: MouseButton) async throws {
        try Task.checkCancellation()
        guard target.element.map({ isTerminal($0.pid) }) == true || isTerminal(hit?.pid, at: target.point)
            || (button == .middle && terminalWindow(at: target.point) != nil) else {
            // What was read may be an overlay that lets the mouse through to the window under it.
            if button == .middle, isOwnerUnknown(at: target.point, hit: hit) { throw ExecutorError.consentStopped(.unverifiable) }
            return
        }
        var candidates: [ActuationAX.HitElement.Control] = []
        var refuses = button == .middle || hit.map { Self.pastes($0, button: button) } == true
        if let element = target.element {
            refuses = refuses || RiskGate.pastes(element.info)
            if let axElement = element.axElement {
                var info = element.info
                if let live = env.elementIdentity(axElement) {
                    info.role = live.role ?? info.role
                    if let label = live.label, !label.isEmpty { info.label = label }
                }
                refuses = refuses || RiskGate.pastes(info)
                candidates = [.init(element: axElement, info: info)]
            }
        } else if let hit {
            candidates = [.init(element: hit.element, info: hit.info)] + hit.controls
        }
        if !refuses {
            for item in candidates where item.info.role == "AXMenuItem" {
                guard let pastes = await env.menuItemPastes(item.element) else { throw ExecutorError.consentStopped(.unverifiable) }
                refuses = refuses || pastes
            }
            try Task.checkCancellation()
        }
        if refuses { throw ExecutorError.failed("in a terminal, paste only with key cmd+v: it asks the user first") }
    }

    private static func pastes(_ hit: ActuationAX.HitElement, button: MouseButton) -> Bool {
        button == .middle || RiskGate.pastes(hit.info) || hit.controls.contains { RiskGate.pastes($0.info) }
    }

    /// By the process. When that can't be told, by the app in front and the windows at `point`.
    private func isTerminal(_ pid: pid_t?, at point: CGPoint? = nil) -> Bool {
        if let bundleID = pid.flatMap(env.bundleID) { return RiskGate.isTerminal(bundleID: bundleID) }
        if RiskGate.isTerminal(bundleID: env.frontmostApp()?.bundleID) { return true }
        return point.flatMap(terminalWindow) != nil
    }

    /// Text that runs a line in a terminal, or is pasted there and may run at once.
    private func runsLines(_ text: String) -> Bool { text.contains(where: \.isNewline) || willPaste(text) }

    /// Whether what follows a model's question, up to its next one, may be pasted or run a line in a terminal. In doubt yes.
    private func mayRunInTerminal() -> Bool {
        let front = env.frontmostApp()
        // In a terminal the queue isn't looked at: the model may still be writing what comes next.
        guard let bundleID = activeKeyboardHold().map({ env.bundleID($0.pid) }) ?? front?.bundleID,
              !RiskGate.isTerminal(bundleID: bundleID) else { return true }
        /// Another app may be in front by then.
        var isElsewhere = false
        for next in queue.map(\.action) {
            switch next {
            case .confirm:
                return false
            case .open:
                isElsewhere = true
            case .click(let target, _, _, _), .drag(_, let target):
                if mayLeadToTerminal(target) { isElsewhere = true }
            case .type(let text):
                if isElsewhere, runsLines(text) { return true }
            case .set(let target, let text):
                if runsLines(text), isElsewhere || mayLeadToTerminal(target) { return true }
            case .key(let combos):
                for combo in combos {
                    if isElsewhere, RiskGate.wouldRunOrPaste(combo) { return true }
                    // Any shortcut may bring up another app: ⌘Tab, ⌘H, ⌘Q, ⌃→, or ⌘Space and a name.
                    if combo.modifiers.contains(.command) || combo.modifiers.contains(.control) { isElsewhere = true }
                }
            default:
                break
            }
        }
        return false
    }

    /// A terminal is there, the Dock, which brings up any app, or nobody knows what.
    private func mayLeadToTerminal(_ target: Target) -> Bool {
        func mayLead(_ pid: pid_t) -> Bool {
            env.bundleID(pid).map { RiskGate.isTerminal(bundleID: $0) || $0 == "com.apple.dock" } ?? true
        }
        switch target {
        case .element(let id):
            return resolver.resolve(elementID: id).map { mayLead($0.pid) } ?? true
        case .point(let canvasPoint):
            let point = resolver.currentCanvas.toScreen(canvasPoint)
            guard let owners = env.windowOwners(point) else { return true }
            return terminalWindow(at: point) != nil || owners.last.map(mayLead) == true
        }
    }

    private func terminalWindow(at point: CGPoint) -> pid_t? {
        env.windowOwners(point)?.first { RiskGate.isTerminal(bundleID: env.bundleID($0)) }
    }

    /// Nothing says whose window is at `point`, so it may be a terminal's. Where no window is, that is the desktop.
    private func isOwnerUnknown(at point: CGPoint, hit: ActuationAX.HitElement?) -> Bool {
        guard let owners = env.windowOwners(point) else { return true }
        // Only the last one counts: the system's own windows above it have no app. One that says what is there is no riddle.
        return owners.last.map { env.bundleID($0) == nil && $0 != hit?.pid } ?? false
    }

    /// The process of the terminal a drop at `point` would land in, 0 when there may be one, nil when there is none.
    /// The windows count also when something was read there: that may be the icon being dragged.
    private func dropTerminal(at point: CGPoint, hit: ActuationAX.HitElement?) -> pid_t? {
        if let hit, isTerminal(hit.pid) { return hit.pid }
        if let owner = terminalWindow(at: point) { return owner }
        return (hit == nil && isTerminal(nil)) || isOwnerUnknown(at: point, hit: hit) ? 0 : nil
    }

    /// Return and Space choose the marked item of an open menu, which may be Paste, and nothing says reliably which one it is.
    /// An open menu takes the keys whatever app is in front.
    private func refuseTerminalMenuKey(at place: KeyPlace) throws {
        guard place.mayChooseMenuItem, env.menuOwners().contains(where: { RiskGate.isTerminal(bundleID: env.bundleID($0)) }) else { return }
        throw ExecutorError.failed("a menu is open in the terminal: click the item you need, or press escape first")
    }

    private struct ClickRisk {
        var isRisky = false
        var operation = ConsentOperation.click
        /// What is at the coordinates; nil for a named element.
        var hit: ActuationAX.HitElement?
        /// The risky button around it, for the question: the icon alone wouldn't say what the click does.
        var enclosing: ActuationAX.HitElement.Control?
        /// What the click presses, as it was read now. Nil when only the model's older screen says so.
        var target: UIElementInfo?
    }

    /// Evaluates click risk against live element metadata, and for coordinate clicks against what is under the point and the
    /// buttons around that. Buttons that can't be read (`missesControls`) are unknown here, which stops no ordinary click.
    private func liveClickRisk(for resolved: ResolvedTarget, originalTarget: Target, button: MouseButton) async -> ClickRisk {
        guard button == .left else { return ClickRisk() }
        var result = ClickRisk()
        func risky(_ operation: ConsentOperation) -> ClickRisk {
            result.isRisky = true
            result.operation = operation
            return result
        }
        var info: UIElementInfo?
        if let element = resolved.element {
            info = element.info
            if let axElement = element.axElement {
                if let live = env.elementIdentity(axElement) {
                    info?.role = live.role ?? element.info.role
                    if let label = live.label, !label.isEmpty { info?.label = label }
                }
                if let current = info, RiskGate.riskyLabel(current) == nil, RiskGate.acceptsDialogWarning(current.label),
                   let liveDialog = await env.dialogText(axElement) {
                    info?.dialog = liveDialog
                }
            }
        } else if let hit = await env.hitElement(resolved.point) {
            result.hit = hit
            info = hit.info
            if let landing = clickLanding(hit), landing.risk != "menu", landing.risk != "trash",
               !CFEqual(landing.control.element, hit.element) {
                info = landing.control.info
                result.enclosing = landing.control
            }
        }
        if info == nil || info.flatMap(RiskGate.riskyLabel) == nil {
            // A hit on an icon inside a risky button must not lower the observed risk.
            if let screen = resolver.lastObservation,
               let observed = RiskGate.element(at: originalTarget, in: screen) {
                if let label = RiskGate.riskyLabel(observed) {
                    return risky(RiskGate.classifyOperation(label: label))
                }
                if RiskGate.confirmsWarning(observed, in: screen) != nil {
                    return risky(.submit)
                }
            }
        }
        guard let info else { return result }
        result.target = info
        if let label = RiskGate.riskyLabel(info) {
            return risky(RiskGate.classifyOperation(label: label))
        }
        if RiskGate.confirmsWarning(info, in: resolver.lastObservation) != nil {
            return risky(.submit)
        }
        return result
    }

    /// Whether the live destination element or hit-tested drop point is Trash/Kosz.
    private func isTrashDrop(_ end: ResolvedTarget) async -> Bool {
        if let element = end.element {
            if let axElement = element.axElement, let live = env.elementIdentity(axElement), let label = live.label {
                if RiskGate.isTrash(label) { return true }
            }
            if RiskGate.isTrash(element.info.label) { return true }
        } else if let hit = await env.hitElement(end.point) {
            if RiskGate.isTrash(hit.info.label) { return true }
        }
        return false
    }

    /// What a drag lets go on: the element the model named, or whatever is at the point. The handle is kept only for one drag.
    private struct DropLook {
        /// It could be read now.
        var isRead = false
        var pid: pid_t?
        var element: AXUIElement?
        var role: String?
        var label: String?
        /// The label and operation of a button that commits something, "trash", or "menu" for any item of an open menu.
        var risk: String?
        /// A risky button, a menu item or the Trash covers the named element, or sits inside it: the drop would land there, not on what was
        /// named, so it is refused from the start and at every later look. What is dragged may cover it too; that is no risk.
        var isCovered = false
        /// What is around the end point could not be read, so it may be inside a risky button.
        var isUncertain = false
        /// Something was found at the end point.
        var hasHit = false
        /// The risky button at a bare point, for the question: the point alone wouldn't say what the drop does.
        var landing: ActuationAX.HitElement.Control?
        var frontPID: pid_t?
        /// The process of the terminal the drop lands in, 0 when that is unknown; nil when it lands in no terminal.
        var terminal: pid_t?

        /// An open menu alone needs no question; one that opens during the drag stops it.
        var isRisky: Bool { risk != nil && risk != "menu" }

        func isSameTarget(as other: DropLook) -> Bool {
            pid == other.pid && Self.same(element, other.element) && role == other.role && label == other.label && risk == other.risk
        }

        static func same(_ one: AXUIElement?, _ two: AXUIElement?) -> Bool {
            guard let one, let two else { return one == nil && two == nil }
            return CFEqual(one, two)
        }
    }

    private func lookAtDrop(_ end: ResolvedTarget, target: Target) async -> DropLook {
        let known = await liveClickRisk(for: end, originalTarget: target, button: .left)
        let hit = await env.hitElement(end.point)
        var look = DropLook(risk: known.isRisky ? known.operation.rawValue : nil, isUncertain: hit?.missesControls ?? false, hasHit: hit != nil,
                            frontPID: env.frontmostApp()?.pid)
        if case .element(let id) = target, let named = end.element {
            look.pid = named.pid
            // A terminal may cover the named element, also one that doesn't say what is at the point.
            look.terminal = dropTerminal(at: end.point, hit: hit)
            if look.terminal ?? 0 == 0, isTerminal(named.pid) { look.terminal = named.pid }
            look.element = named.axElement
            if let axElement = named.axElement {
                let live = env.elementIdentity(axElement)
                look.isRead = live != nil
                look.role = live?.role
                look.label = live?.label
            } else if let info = resolver.resolve(elementID: id)?.info {
                look.isRead = true
                look.role = info.role
                look.label = info.label
            }
            if RiskGate.isTrash(look.label ?? named.info.label) { look.risk = "trash" }
            if look.risk == nil, look.role == "AXMenuItem" || look.role == "AXMenuBarItem" { look.risk = "menu" }
            if let landing = hit.flatMap(Self.riskyLanding) {
                // Only the named element itself may be there: a Send button inside a named window or list, or another button
                // inside a risky one, is not what was named. Without a handle, the same role and label count as it.
                look.isCovered = !(named.axElement.map { CFEqual($0, landing.element) }
                    ?? (landing.info.role == look.role && landing.info.label == look.label))
            }
            return look
        }
        look.terminal = dropTerminal(at: end.point, hit: hit)
        guard let hit else { return look }
        let landing = Self.riskyLanding(hit)
        look.landing = landing
        look.isRead = true
        look.pid = hit.pid
        look.element = landing?.element ?? hit.element
        look.role = (landing?.info ?? hit.info).role
        look.label = (landing?.info ?? hit.info).label
        look.risk = landing.map { RiskGate.isTrash($0.info.label) ? "trash" : Self.dropRisk($0.info) } ?? look.risk
        return look
    }

    /// The risky button, menu item or Trash a drop on `hit` lands on: the element itself, or one it is a part of.
    private static func riskyLanding(_ hit: ActuationAX.HitElement) -> ActuationAX.HitElement.Control? {
        if RiskGate.isTrash(hit.info.label) || dropRisk(hit.info) != nil { return .init(element: hit.element, info: hit.info) }
        return hit.controls.first { control in
            // A long link around an icon that only mentions the Trash later on, "How to delete a file", is no Trash.
            let words = RiskGate.words(control.info.label)
            let namesTrash = control.info.role != "AXLink" || words.count <= 3 || words.first.map(RiskGate.isTrash) == true
            return dropRisk(control.info) != nil || (RiskGate.isTrash(control.info.label) && namesTrash)
        }
    }

    private static func dropRisk(_ info: UIElementInfo) -> String? {
        if let label = RiskGate.riskyLabel(info) { return "\(RiskGate.classifyOperation(label: label).rawValue)|\(label)" }
        if let warning = RiskGate.confirmsWarning(info, in: nil) { return "warning|\(info.label)|\(warning)" }
        return info.role == "AXMenuItem" || info.role == "AXMenuBarItem" ? "menu" : nil
    }

    /// Stops when the drop would no longer land on what was looked at `before`.
    /// Until the button goes down everything must be the same. From then on, a harmless target may change into another harmless
    /// one, because a window, a slider's knob or a list row moves along with the pointer. A risky one must stay itself.
    private func confirmDrop(_ end: ResolvedTarget, target: Target, isStill before: DropLook, isReleasing: Bool) async throws {
        let now = await lookAtDrop(end, target: target)
        if now.isCovered || (now.terminal != nil && now.terminal != before.terminal) { throw ExecutorError.consentStopped(.changed) }
        // Some apps never say what is at a point; one that did and no longer does hides what covers the target now.
        if now.isUncertain || (before.hasHit && !now.hasHit) { throw ExecutorError.consentStopped(.unverifiable) }
        guard now.isRead else {
            // Unreadable from the start, with nothing risky known there, and still in the same known app.
            guard !before.isRead, before.risk == nil, now.risk == nil, let pid = before.frontPID, pid > 0, now.frontPID == pid
            else { throw ExecutorError.consentStopped(.unverifiable) }
            return
        }
        let isHarmless = before.risk == nil && now.risk == nil
        if before.isRead ? !now.isSameTarget(as: before) : !isHarmless {
            guard isReleasing, isHarmless else { throw ExecutorError.consentStopped(.changed) }
        }
        if !isHarmless, case .element = target, let axElement = end.element?.axElement {
            switch env.currentFrame(axElement) {
            case .frame(let frame): guard frame.contains(end.point) else { throw ExecutorError.consentStopped(.changed) }
            case .gone: throw ExecutorError.consentStopped(.changed)
            case .unavailable: throw ExecutorError.consentStopped(.unverifiable)
            }
        }
    }

    /// Where a cancelled drag lets go: at its start, or beside it when a button, a menu or a terminal is there. A drag that only
    /// selects text in `terminal` may end in it.
    private func harmlessPoint(near start: CGPoint, selectingIn terminal: pid_t?) async -> CGPoint {
        for (dx, dy) in [(0, 0), (0, -60), (0, 60), (-120, 0), (120, 0)] as [(CGFloat, CGFloat)] {
            let point = CGPoint(x: start.x + dx, y: start.y + dy)
            guard let hit = await env.hitElement(point), !RiskGate.committingRoles.contains(hit.info.role), hit.controls.isEmpty, !hit.missesControls,
                  !RiskGate.menuOpenerRoles.contains(hit.info.role), !RiskGate.isTrash(hit.info.label),
                  dropTerminal(at: point, hit: hit).map({ $0 == terminal }) ?? true else { continue }
            return point
        }
        if let press = hooks.press { await press([KeyCombo(key: "escape")]) } else { input.cancelDrag() }
        return start
    }

    /// Text or a file dropped into a terminal is a paste nobody was asked about. Only a drag that selects text may end there: one
    /// that starts in the same terminal, with nothing selected yet that it could carry along.
    private func requireSelecting(from start: ResolvedTarget, in terminal: pid_t) async throws {
        if terminal == 0, !isTerminal(nil) { throw ExecutorError.consentStopped(.unverifiable) }
        let hit = await env.hitElement(start.point)
        var selected: Int?
        if let hit { selected = await env.textState(hit.element)?.selectionLength }
        try Task.checkCancellation()
        guard let hit, hit.pid > 0, hit.pid == terminal, (start.element?.pid ?? hit.pid) == hit.pid else {
            throw ExecutorError.failed("nothing can be dropped into a terminal; type it, or paste with key cmd+v, which asks the user first")
        }
        guard let selected else { throw ExecutorError.consentStopped(.unverifiable) }
        guard selected == 0 else {
            throw ExecutorError.failed("text is selected in this terminal and a drag could paste it; click once to clear the selection, then drag")
        }
    }

    /// Pressing the mouse on a menu opens it under the drag, and letting go chooses an item nobody has looked at.
    /// Returns what the drag would move, when that is a slider or a window.
    private func refuseMenuDrag(from start: ResolvedTarget, target: Target) async throws -> ActuationAX.HitElement.Grip? {
        let menuRoles = RiskGate.menuOpenerRoles.union(["AXMenuItem"])
        var roles = [start.element?.info.role]
        if let axElement = start.element?.axElement { roles.append(env.elementIdentity(axElement)?.role) }
        let hit = await env.hitElement(start.point)
        roles.append(hit?.info.role)
        if start.element == nil, let screen = resolver.lastObservation {
            roles.append(RiskGate.element(at: target, in: screen, roles: menuRoles)?.role)
        }
        // Pressed and released on an item of an open menu, a drag is a click on it.
        if hit?.controls.contains(where: { $0.info.role == "AXMenuItem" }) == true { roles.append("AXMenuItem") }
        try Task.checkCancellation()
        guard start.element?.info.isMenuBarItem == true || roles.contains(where: { $0.map(menuRoles.contains) == true })
        else {
            // An icon the model named in a title bar is not the window, whatever the app reports there.
            let mayBeGrip = start.element.map { ["AXSlider", "AXValueIndicator", "AXStaticText"].contains($0.info.role) } ?? true
            return mayBeGrip ? hit?.grip : nil
        }
        throw ExecutorError.failed("a drag can't start on a menu or pop-up button; click it, look, then click the item")
    }

    /// Focuses the target, checks that the focus landed on it, selects all, then types the text
    /// (or deletes when empty). A target that can never take text, or a focus that stays elsewhere
    /// (the click hit a label or padding), is refused before ⌘A, so a document or page around the
    /// field is never selected and replaced.
    private func set(_ target: Target, to text: String, action: Action, generation gen: Int) async throws {
        try refuseControlCharacters(in: text, bundleID: env.frontmostApp()?.bundleID)
        let info = elementInfo(for: target)
        if case .element(let id) = target, let refusal = SetFocusCheck.preflight(targetRole: info?.role, id: id) {
            throw ExecutorError.failed(refusal)
        }
        if let info { try refusePassword(info) }
        // PIN, CVV, card number and code fields: these ask.
        let knownSecure = info.map { ConsentGuard.hasCodeRules($0.label) } ?? false
        let resolved = try await resolveEnabled(target)
        // Before the text is shown, any question or a click: what the target is now, or what is under the point.
        let kindKnown = try await refusePasswordTarget(resolved)
        let description: String
        if knownSecure {
            description = L10n.format("executor.activity.set_secure", phrase(for: target))
        } else if kindKnown {
            description = L10n.format("executor.activity.set_text", phrase(for: target), Self.firstPart(of: text).truncatedForDisplay(32))
        } else {
            description = L10n.format("executor.activity.set_hidden", phrase(for: target))
        }
        try announce(action, description)
        let elementID: Int?
        if case let .element(id) = target { elementID = id } else { elementID = nil }
        let isShell = RiskGate.dangerousShellText(text) != nil
        let front = env.frontmostApp()
        let isMessagingNewline = text.contains(where: \.isNewline)
            && RiskGate.isMessagingApp(bundleID: front?.bundleID, appName: front?.name)
        let setRisky = knownSecure || isShell || isMessagingNewline

        // Text after a Tab or Return goes to another field: this question shows only what goes into this one,
        // when `confirmEveryChange` makes every later piece ask for itself. A shell command is always shown
        // whole. The approval still covers all of the text (`rawOperationPayload`).
        let ownPart = Self.firstPart(of: text)
        let moreFollows = settings.confirmEveryChange && !isShell && !willPaste(text) && Self.hasText(String(text.dropFirst(ownPart.count)))
        let shownText = moreFollows ? ownPart.filter { $0 != "\t" && !$0.isNewline } + " …" : text

        // Coordinates alone don't say which field the user was asked about.
        var isAsked = false
        var askedField: AXUIElement?
        func rememberField() async {
            isAsked = true
            if resolved.element == nil { askedField = await env.hitElement(resolved.point)?.element }
        }

        // This yes also covers the paste, and in a terminal that may run at once.
        let runsLines = runsLines(text)
        func answer(_ snapshot: ConsentSnapshot) -> ConsentAnswer {
            .text(text, runsInTerminal: runsLines && isTerminal(snapshot.target.pid))
        }

        // Approve before clicking into a field if known risky or confirmEveryChange is active.
        var approvedSet: ApprovedConsent?
        if ConsentGuard.shouldConfirm(action: action, isRisky: setRisky, confirmEveryChange: settings.confirmEveryChange) {
            let operation: ConsentOperation = knownSecure ? .password : (isMessagingNewline ? .send : .set)
            let request = ConsentCaptureRequest(
                operation: operation,
                operationDetail: L10n.format("risk.consent.set_value", phrase(for: target)),
                rawOperationPayload: "set:\(target.shortDescription)|\(text)",
                isRisky: setRisky,
                salt: ConsentGuard.newSalt(),
                elementID: elementID,
                axElement: resolved.element?.axElement,
                point: resolved.element?.axElement == nil ? resolved.point : nil,
                typedText: shownText,
                typedTextIsSensitive: knownSecure || !kindKnown
            )
            await rememberField()
            approvedSet = try await requestLiveConsent(request, generation: gen, answer: answer)
        } else if owedQuestion?.generation == gen {
            // Before the field is touched: replacing its text is an effect, too. It may have changed during the question.
            await rememberField()
            try await askOwedQuestion(gen)
            guard let now = try? resolve(target), now.point == resolved.point else { throw ExecutorError.consentStopped(.changed) }
            _ = try await refusePasswordTarget(resolved)
        }

        let field: ActuationAX.FocusedField
        if !knownSecure, let focused = try await focusWithoutClicking(resolved) {
            field = focused
        } else {
            try await withPointerPassThrough(at: [resolved.point]) {
                await glide(to: resolved.point)
                try Task.checkCancellation()
                if let approvedSet {
                    try await verifyLiveConsent(approvedSet, generation: gen)
                }
                // The target may have become a password field while the question was up or the pointer moved.
                if resolved.element?.axElement != nil { _ = try await refusePasswordTarget(resolved, beforeClick: true) }
                // A failed live frame read can leave the old point intact. Check the actual field even without a prompt.
                try verifyClickPoint(target, resolved: resolved, requireHit: true)
                if resolved.element?.axElement == nil {
                    guard case .point = target, let hit = await env.hitElement(resolved.point),
                          hit.info.isTextInput, hit.info.enabled,
                          hit.pid == env.frontmostApp()?.pid else { throw ExecutorError.consentStopped(.unverifiable) }
                    if isAsked {
                        guard let askedField else { throw ExecutorError.consentStopped(.unverifiable) }
                        guard CFEqual(askedField, hit.element) else { throw ExecutorError.consentStopped(.changed) }
                    }
                    try refusePassword(hit)
                    try Task.checkCancellation()
                }
                await clickInput(at: resolved.point, button: .left, count: 1, modifiers: [])
                try Task.checkCancellation()
                overlay.showClickRipple(at: resolved.point)
                await settle(Self.clickSettle)
            }
            try Task.checkCancellation()
            await prepareKeyboard()
            field = try await focusAfterClick(on: resolved.element?.axElement ?? askedField, target: target)
        }
        try checkCurrent(gen)
        focusBeforeKey = nil // this target has the focus now
        try await ensureKeyboardTarget()
        let place = KeyPlace(app: env.frontmostApp())

        // The element list may not have flagged it (e.g. a coordinate target): check what got focus.
        try refusePassword(field)
        let liveSecure = knownSecure || field.security != .notSecure
        if liveSecure && !knownSecure {
            let request = ConsentCaptureRequest(
                operation: .password,
                operationDetail: L10n.format("risk.consent.set_value", phrase(for: target)),
                rawOperationPayload: "set-secure:\(target.shortDescription)|\(text)",
                isRisky: true,
                salt: ConsentGuard.newSalt(),
                elementID: elementID,
                axElement: field.element ?? resolved.element?.axElement,
                typedText: text,
                typedTextIsSensitive: true
            )
            approvedSet = try await requestLiveConsent(request, generation: gen, answer: answer)
        }
        await prepareKeyboard()
        if let approvedSet { try await verifyLiveConsent(approvedSet, generation: gen) }
        try await requireSameFocus(field)
        try confirmProcess(of: place)
        await pressInput([KeyCombo(modifiers: [.command], key: "a")])
        await settle(Self.keySettle)
        try Task.checkCancellation()
        if text.isEmpty {
            if let approvedSet { try await verifyLiveConsent(approvedSet, generation: gen) }
            try await requireSameFocus(field)
            try confirmProcess(of: place)
            await pressInput([KeyCombo(key: "delete")])
            breakTerminalLines(ofApp: env.frontmostApp()?.pid)
            await settle(Self.keySettle)
        } else {
            try await typeGuarded(text, firstField: field, action: action,
                                  approvedSet: approvedSet, generation: gen)
        }
    }

    private func requireSameFocus(_ expected: ActuationAX.FocusedField) async throws {
        let current = await env.focusedField()
        try Task.checkCancellation()
        try refusePassword(current)
        // A kind that settled since (`.unknown`, now an ordinary field) is fine.
        guard expected.isSameElement(as: current),
              expected.security == current.security || (expected.security == .unknown && current.security == .notSecure) else {
            throw ExecutorError.consentStopped(.changed)
        }
    }

    /// Stops for good when `field` is a password field; no approval allows text there.
    private func refusePassword(_ field: ActuationAX.FocusedField) throws {
        if field.isPassword { throw ExecutorError.consentStopped(.password) }
    }

    private func refusePassword(_ target: UIElementInfo) throws {
        if target.isSecure || ConsentGuard.isPasswordLabel(target.label) { throw ExecutorError.consentStopped(.password) }
    }

    private func refusePassword(_ hit: ActuationAX.HitElement) throws {
        try refusePassword(hit.info)
        if let field = hit.field { try refuseLabelled(field) }
    }

    /// Like `refusePassword`, but for the target of `set`: its label counts whatever its role is.
    private func refuseLabelled(_ target: ActuationAX.FocusedField) throws {
        if target.security == .secure || target.labels.contains(where: ConsentGuard.isPasswordLabel) {
            throw ExecutorError.consentStopped(.password)
        }
    }

    /// Reads what `set` is about to focus (kind and all labels) and refuses a password field. Returns
    /// whether the target is reliably an ordinary field; until then its text is not shown anywhere.
    /// `beforeClick`: what the click would land on must be fully known, or the action stops.
    private func refusePasswordTarget(_ resolved: ResolvedTarget, beforeClick: Bool = false) async throws -> Bool {
        if let axElement = resolved.element?.axElement {
            let live = await env.describeField(axElement)
            try Task.checkCancellation()
            try refuseLabelled(live)
            // The click lands on what is at the point: a protected field inside a container or combo box.
            var hit = await env.hitElement(resolved.point)
            try Task.checkCancellation()
            if let hit { try refusePassword(hit) }
            var hitKnown = hit.map { $0.field?.security != .unknown } ?? false
            if beforeClick, !hitKnown { // a slow app gets one more try
                hit = await env.hitElement(resolved.point)
                try Task.checkCancellation()
                if let hit { try refusePassword(hit) }
                hitKnown = hit.map { $0.field?.security != .unknown } ?? false
            }
            if beforeClick, !hitKnown { throw ExecutorError.consentStopped(.unverifiable) }
            return live.security == .notSecure && (hit == nil || hitKnown)
        }
        guard resolved.element == nil, let hit = await env.hitElement(resolved.point) else {
            try Task.checkCancellation()
            return false
        }
        try Task.checkCancellation()
        try refusePassword(hit)
        return hit.info.isTextInput && (hit.field.map { $0.security == .notSecure } ?? true)
    }

    /// The last look right before text goes in: the focus may have moved, or the field changed its kind,
    /// since `field` was read, also between two chunks of the text. `place` must still be the same, and its app a
    /// known process. `isBound` text (`set`, anything the user approved, a sensitive field or one of unknown
    /// kind, a paste) must land in `field` itself.
    private func validateText(into field: ActuationAX.FocusedField, isBound: Bool, pastes: Bool, place: KeyPlace,
                              generation gen: Int) async throws {
        let live = await env.focusedField()
        try checkCurrent(gen)
        try refusePassword(live)
        if live.security == .unknown, field.security != .unknown { throw ExecutorError.consentStopped(.unverifiable) }
        // A code, PIN or card field that came up since: this text was not judged for it.
        if Self.isSensitive(live), !Self.isSensitive(field) { throw ExecutorError.consentStopped(.changed) }
        guard let pid = place.app?.pid, pid > 0 else { throw ExecutorError.consentStopped(.unverifiable) }
        guard env.frontmostApp()?.pid == pid else { throw ExecutorError.consentStopped(.changed) }
        if isBound || pastes || Self.isSensitive(field) {
            // Without an element there is nothing to compare; that is not a change.
            guard field.element != nil, live.element != nil else { throw ExecutorError.consentStopped(.unverifiable) }
            guard field.isSameElement(as: live) else { throw ExecutorError.consentStopped(.changed) }
        }
        if pastes {
            guard let element = field.element, ActuationAX.pid(of: element) == pid else { throw ExecutorError.consentStopped(.changed) }
        }
        try await confirmPlace(place)
        focusBeforeKey = nil
    }

    /// A PIN, card, code or other sensitive field, or one of unknown kind.
    private static func isSensitive(_ field: ActuationAX.FocusedField) -> Bool {
        field.security != .notSecure || field.labels.contains(where: ConsentGuard.hasCodeRules)
    }

    /// The focus text is about to go to. After a Tab or Return, also one from an earlier action or batch, it
    /// waits for the focus to move: apps report it a little later, and the old field would hide a password
    /// field. The wait happens once; a key that never seemed to land keeps counting for later looks.
    private func focusForText(generation gen: Int) async throws -> ActuationAX.FocusedField {
        guard let note = focusBeforeKey else {
            let field = await env.focusedField()
            try checkCurrent(gen)
            return field
        }
        let field = await focusedField(after: note)
        try checkCurrent(gen)
        if field.security == .unknown {
            focusBeforeKey?.hasWaited = true
        } else {
            focusBeforeKey = nil
        }
        return field
    }

    /// Notes the focus before `combos` press a Tab or Return.
    private func noteFocus(before combos: [KeyCombo], generation gen: Int) async throws {
        guard let key = combos.last(where: { $0.focusMovingKey != nil })?.focusMovingKey else { return }
        let field = try await focusForText(generation: gen)
        var text: ActuationAX.TextState?
        if key == "\t", combos.count == 1 { text = await textBeforeTab(in: field) }
        try checkCurrent(gen)
        focusBeforeKey = FocusNote(field: field, key: key, text: text)
    }

    // MARK: Tab inside a text area

    private func textBeforeTab(in field: ActuationAX.FocusedField) async -> ActuationAX.TextState? {
        guard focusRules.insertedTabNeedsNoQuestion, field.role == kAXTextAreaRole, field.security != .secure, !field.isPassword,
              let element = field.element else { return nil }
        return await env.textState(element)
    }

    private func showsInsertedTab(_ field: ActuationAX.FocusedField, since note: FocusNote) async -> Bool {
        guard focusRules.insertedTabNeedsNoQuestion, note.key == "\t", let before = note.text,
              field.role == kAXTextAreaRole, field.security == .notSecure, !field.isPassword,
              field.isSameElement(as: note.field), let element = field.element,
              let now = await env.textState(element) else { return false }
        return now.shows(inserted: note.inserted, since: before)
    }

    /// The fast way into a native field: ask the app to focus it through accessibility, skipping
    /// the glide and the click. Only for an element of the frontmost app (AX focus doesn't
    /// activate an app, so keys would go elsewhere), and only when reading the focus back shows
    /// the target has it. Nil means "click it instead".
    private func focusWithoutClicking(_ resolved: ResolvedTarget) async throws -> ActuationAX.FocusedField? {
        guard let element = resolved.element, let axElement = element.axElement,
              element.pid == env.frontmostApp()?.pid else { return nil }
        await prepareKeyboard()
        _ = try await refusePasswordTarget(resolved)
        guard !Task.isCancelled, await env.focusElement(axElement) else { return nil }
        let field = await env.focusedField()
        let relation = await env.focusRelation(field.element, axElement)
        return SetFocusCheck.focusLanded(focusedRole: field.role, relation: relation) ? field : nil
    }

    /// After `set` clicked its target, reads the focus until it lands on the target (see
    /// `SetFocusCheck.decide`) and returns that reading; throws when it never does.
    private func focusAfterClick(on axTarget: AXUIElement?, target: Target) async throws -> ActuationAX.FocusedField {
        let name: String
        switch target {
        case .element(let id): name = "#\(id)"
        case .point(let point): name = Self.pointText(point)
        }
        let deadline = env.uptime() + Self.focusLandTimeout.actuationMilliseconds / 1_000
        while true {
            let deadlinePassed = env.uptime() >= deadline
            let field = await env.focusedField()
            try Task.checkCancellation()
            var relation = SetFocusCheck.FocusRelation.unknown
            if let axTarget { relation = await env.focusRelation(field.element, axTarget) }
            switch SetFocusCheck.decide(targetIsElement: axTarget != nil, focusedRole: field.role, relation: relation,
                                        deadlinePassed: deadlinePassed, targetName: name) {
            case .proceed:
                return field
            case .wait:
                await settle(Self.focusLandPoll)
                try Task.checkCancellation()
            case .refuse(let message):
                throw ExecutorError.failed(message)
            }
        }
    }

    /// Runs a pointer action while Glide's own windows at `points` let mouse events through.
    /// Perception never shows those windows (the command panel at the top center of the screen),
    /// so the model aims at what is under them; without this the click, scroll or hover would land
    /// on the panel, and a click would also give it keyboard focus.
    private func withPointerPassThrough(at points: [CGPoint], _ body: () async throws -> Void) async throws {
        if inputHooksForTesting != nil { return try await body() }
        let windows = ActuationWindows.letMouseThrough(at: points)
        guard !windows.isEmpty else { return try await body() }
        defer { ActuationWindows.restoreMouse(windows) }
        await settle(Self.passThroughSettle) // let the window server apply it before the first event
        try await body()
        await settle(Self.passThroughSettle) // route the last events before the panel takes the mouse back
    }

    /// Glides the real pointer and the overlay's cursor badge together.
    private func glide(to point: CGPoint) async {
        let duration = glideDuration(to: point)
        overlay.moveAgentCursor(to: point, duration: duration)
        await moveMouseInput(to: point, duration: duration)
    }

    /// The configured glide, shortened for short hops (40 % minimum, full length from 600 pt).
    private func glideDuration(to point: CGPoint) -> TimeInterval {
        let base = settings.mouseSpeed.glideDuration
        guard base > 0 else { return 0 }
        let from = currentMouseLocation()
        let distance = Double(hypot(point.x - from.x, point.y - from.y))
        guard distance >= 1 else { return 0 }
        return base * min(1, max(0.4, distance / 600))
    }

    /// Short sleep so the target app can keep up; cancellation is noticed by the next check.
    private func settle(_ duration: Duration) async {
        await env.waitForSettle(duration)
    }

    // MARK: - Input hooks (real InputController unless replaced in tests)

    private func currentMouseLocation() -> CGPoint { hooks.mouseLocation?() ?? input.mouseLocation }
    private func moveMouseInput(to point: CGPoint, duration: TimeInterval) async {
        if let move = hooks.moveMouse { await move(point, duration) } else { await input.moveMouse(to: point, duration: duration) }
    }
    private func clickInput(at point: CGPoint, button: MouseButton, count: Int, modifiers: [KeyModifier],
                            goOn: @MainActor () async -> Bool = { true }) async {
        if let click = hooks.click {
            for n in 1...max(count, 1) where n > 1 { guard await goOn() else { return } }
            await click(point, button, count, modifiers)
        } else {
            await input.click(at: point, button: button, count: count, modifiers: modifiers, goOn: goOn)
        }
    }
    private func dragInput(from start: CGPoint, to end: CGPoint, duration: TimeInterval,
                           release: @MainActor () async -> CGPoint) async {
        if let drag = hooks.drag {
            await drag(start, end, duration, release)
        } else {
            await input.drag(from: start, to: end, duration: duration, release: release)
        }
    }
    private func scrollInput(at point: CGPoint?, dx: Int, dy: Int) async {
        if let scroll = hooks.scroll { await scroll(point, dx, dy) } else { await input.scroll(at: point, dx: dx, dy: dy) }
    }
    /// `approval` is the yes to this very paste or Return; it is checked once more right before the event. Typed text goes in
    /// pieces that change the field, so its yes is checked before the first one.
    private func typeInput(_ text: String, field: ActuationAX.FocusedField, isBound: Bool, place: KeyPlace,
                           approval: ApprovedConsent? = nil, generation gen: Int) async throws {
        let pastes = willPaste(text)
        // Until all of the text is in, the line in a terminal is not known.
        let line = place.isTerminal ? typedText(at: place, or: "") : nil
        if place.isTerminal { setTerminalLine(nil, at: place) }
        if let type = hooks.type {
            if pastes || Self.hasText(text) {
                try await validateText(into: field, isBound: isBound, pastes: pastes, place: place, generation: gen)
            } else {
                try await confirmPlace(place)
            }
            try await confirmApproval(approval, at: place, generation: gen)
            await type(text)
            if Self.hasText(text) { hasSentText = true }
        } else {
            do {
                try await input.type(text, validate: {
                    try await self.validateText(into: field, isBound: isBound, pastes: pastes, place: place, generation: gen)
                }, validatePaste: {
                    try await self.validateText(into: field, isBound: isBound, pastes: pastes, place: place, generation: gen)
                    try await self.confirmApproval(approval, at: place, generation: gen)
                }, validateKey: {
                    try await self.confirmPlace(place)
                    try await self.confirmApproval(approval, at: place, generation: gen)
                }, entered: { self.hasSentText = true })
            } catch is NoteError {
                throw ExecutorError.consentStopped(.unverifiable)
            }
        }
        try Task.checkCancellation()
        guard place.isTerminal else { return }
        if text.allSatisfy(\.isNewline) {
            endTerminalLine(at: place)
        } else if let line, !text.contains("\t"), !Self.isSensitive(field) {
            setTerminalLine(line + text, at: place)
        }
    }
    private func pressInput(_ combos: [KeyCombo]) async {
        if let press = hooks.press { await press(combos) } else { await input.press(combos) }
    }
    private func willPaste(_ text: String) -> Bool { hooks.willPaste?(text) ?? input.willPaste(text) }
    private func unknownKeys(in combos: [KeyCombo]) -> [String] { hooks.unknownKeys?(combos) ?? input.unknownKeys(in: combos) }
    private func openTarget(_ target: String, approve: (String) async throws -> Void) async throws -> AppLauncher.OpenResult {
        if let open = hooks.openTarget { return try await open(target, approve) }
        return try await launcher.open(target, approve: approve)
    }
    private func openWebPage(_ url: URL, in browser: AppLauncher.FrontBrowser) async throws -> AppLauncher.OpenResult {
        if let open = hooks.openWebPage { return try await open(url, browser) }
        return try await launcher.openWebPage(url, in: browser)
    }
    private func frontmostBrowser() -> AppLauncher.FrontBrowser? {
        if let get = hooks.frontmostBrowser { return get() }
        return AppLauncher.frontmostBrowserWithWindow()
    }

    // MARK: - Keyboard actions

    /// The command panel keeps keyboard focus after the user types an instruction or answers a
    /// question; hand it back to the app being controlled before posting keys.
    private func prepareKeyboard() async {
        if inputHooksForTesting == nil, ActuationWindows.resignKeyFocus() { await settle(Self.focusSettle) }
    }

    /// Refuses to post keys when they would go to the wrong app: a system dialog the model hasn't
    /// seen is in front, or an `open` returned before its app came to the front (`keyboardHold`).
    /// In the second case it waits up to 500 ms for that app first. It never activates the app
    /// itself: that could pull focus away from a dialog the app just opened. Costs one frontmost
    /// lookup when nothing is held.
    private func ensureKeyboardTarget() async throws {
        try checkInstantKeyTarget()
        let front = env.frontmostApp()
        let observedBundle = resolver.lastObservation?.bundleID
        if KeyboardTarget.isUnseenSystemPrompt(frontBundle: front?.bundleID, observedBundle: observedBundle) {
            Self.logger.info("Keys refused: unseen system prompt in front")
            throw ExecutorError.failed(KeyboardTarget.systemPromptMessage(front: front?.name))
        }
        guard var hold = activeKeyboardHold() else { return }
        let ownPID = env.ownPID()
        // After one refusal in this batch, later keys are refused at once instead of waiting again.
        let deadline = ContinuousClock.now + (hold.refused ? .zero : Self.keyboardTargetTimeout)
        while true {
            let currentFront = env.frontmostApp()
            switch KeyboardTarget.verdict(pending: hold.pid, front: currentFront?.pid, ownPID: ownPID,
                                          deadlinePassed: ContinuousClock.now >= deadline) {
            case .proceed:
                keyboardHold = nil
                return
            case .wait:
                await env.waitForSettle(Self.keyboardTargetPoll)
                try Task.checkCancellation()
            case .refuse:
                hold.refused = true
                keyboardHold = hold
                Self.logger.info("Keys refused: expected app not in front")
                throw ExecutorError.failed(KeyboardTarget.refusalMessage(front: currentFront?.name, expected: hold.name))
            }
        }
    }

    /// The keyboard hold, unless it has ended (the model looked again, the queue was cancelled, or
    /// it expired).
    private func activeKeyboardHold() -> KeyboardTarget.Hold? {
        guard let hold = keyboardHold else { return nil }
        if hold.isStale(observationStamp: resolver.lastObservation?.timestamp, generation: generation,
                        now: env.uptime()) {
            keyboardHold = nil
            return nil
        }
        return hold
    }

    /// Loads `url` in the frontmost browser's current tab: ⌘L, then the address and Return, but
    /// only once the focus is in the browser's address bar and not in a field of the page. False
    /// when it never got there (nothing was typed).
    private func openInCurrentTab(_ url: URL, in browser: AppLauncher.FrontBrowser, generation gen: Int) async throws -> Bool {
        if let custom = hooks.openWebPageInCurrentTab {
            return try await custom(url, browser)
        }
        await prepareKeyboard()
        try Task.checkCancellation()
        guard env.frontmostApp()?.pid == browser.pid else { throw ExecutorError.consentStopped(.changed) }
        await pressInput([KeyCombo(modifiers: [.command], key: "l")])
        await settle(Self.keySettle)
        let deadline = ContinuousClock.now + Self.focusLandTimeout
        while true {
            try Task.checkCancellation()
            if await isAddressBarFocused(browserPID: browser.pid) { break }
            guard ContinuousClock.now < deadline else { return false }
            await settle(Self.focusLandPoll)
        }
        try Task.checkCancellation()
        let place = KeyPlace(app: env.frontmostApp())
        guard place.app?.pid == browser.pid else {
            throw ExecutorError.consentStopped(.changed)
        }
        let addressField = await env.focusedField()
        guard await isAddressBarFocused(browserPID: browser.pid) else { throw ExecutorError.consentStopped(.changed) }
        try await typeInput(url.absoluteString, field: addressField, isBound: true, place: place, generation: gen)
        try await requireSameFocus(addressField)
        guard env.frontmostApp()?.pid == browser.pid else { throw ExecutorError.consentStopped(.changed) }
        await pressInput([KeyCombo(key: "return")])
        await settle(Self.keySettle)
        return true
    }

    /// Whether the keyboard focus is the address bar of the browser with `browserPID`.
    private func isAddressBarFocused(browserPID: pid_t) async -> Bool {
        let field = await env.focusedField()
        guard let element = field.element else { return false }
        let pidMatches = ActuationAX.pid(of: element) == browserPID
        // Only walk the parents of something that could be an address bar.
        guard pidMatches, let role = field.role, AddressBarCheck.roles.contains(role) else { return false }
        let inWebArea = await env.isInsideWebArea(element)
        return AddressBarCheck.accepts(role: role, inWebArea: inWebArea, pidMatches: pidMatches)
    }

    /// Runs a launcher call, turning its errors into feedback for the model; a decline, consent stop
    /// and cancellation pass through unchanged.
    private func launcherResult(_ body: () async throws -> AppLauncher.OpenResult) async throws -> AppLauncher.OpenResult {
        let result: AppLauncher.OpenResult
        do {
            result = try await body()
        } catch let error as ExecutorError {
            throw error // the user declined or consent stopped
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ExecutorError.failed(error.localizedDescription)
        }
        try Task.checkCancellation()
        return result
    }

    /// Reports what `open` did. When its app isn't in front yet, keys are held for it so they
    /// don't land in the previous app; an `open` that did bring its app forward ends any hold.
    private func adoptOpenResult(_ result: AppLauncher.OpenResult, note: String?, generation gen: Int) {
        var message = result.message
        if let note { message += " (\(note))" }
        openedAppPID = result.pid
        if let pending = result.notFrontmost {
            keyboardHold = KeyboardTarget.Hold(pid: pending.pid, name: pending.name,
                                               observationStamp: resolver.lastObservation?.timestamp, generation: gen,
                                               setAt: env.uptime())
            message += "; keys wait for it and are refused if another app stays in front"
        } else {
            keyboardHold = nil
        }
        addFeedback(message)
    }

    /// Types `text` in parts that end after each Tab or Return, because those keys can move focus (from a
    /// user name to a password field, say). The focus is read after every one of them, and a password
    /// field stops the rest, even when only another Tab follows. Every segment checks shell danger,
    /// messaging-app Return, and `confirmEveryChange`; no model `confirm`, single-word match, or identical
    /// label waives live consent.
    private func typeGuarded(_ text: String, firstField: ActuationAX.FocusedField, action: Action,
                             approvedSet: ApprovedConsent?, generation gen: Int) async throws {
        let pastes = willPaste(text)
        let parts = pastes ? [text] : Self.focusParts(of: text)
        var field = firstField
        let setAlreadyCoveredInitialPart = approvedSet != nil
        let isSet: Bool
        if case .set = action { isSet = true } else { isSet = false }
        var lastNote: FocusNote?
        for (index, part) in parts.enumerated() {
            if index > 0, let note = lastNote {
                field = await focusedField(after: note)
                try Task.checkCancellation()
                try refusePassword(field)
                if Self.hasText(part) { try announce(action, Self.typeDescription(part, into: field)) }
            }
            let hasNewline = part.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
            // Without a paste, the Return at the end of the part is judged on its own (`approveKey`).
            var place = await lookAtPlace { bundleID in
                RiskGate.isTerminal(bundleID: bundleID) || (pastes && hasNewline && Self.isBrowser(bundleID))
            }
            try Task.checkCancellation()
            let front = place.app
            try refuseControlCharacters(in: part, bundleID: front?.bundleID)
            place.mayChooseMenuItem = true // also a space, or a letter and then a Return
            try refuseTerminalMenuKey(at: place)
            var textBefore: ActuationAX.TextState?
            if !pastes, part.hasSuffix("\t") { textBefore = await textBeforeTab(in: field) }
            // Set when the user approved this part.
            var isBound = isSet
            // A further Tab or Return on its own puts nothing into a field of unknown kind.
            let isSensitive = field.security != .notSecure && (index == 0 || Self.hasText(part))
            let isShell = RiskGate.dangerousShellText(part) != nil
            let isMessagingSend = place.page == .chat
                || (hasNewline && RiskGate.isMessagingApp(bundleID: front?.bundleID, appName: front?.name))
            let runsInTerminal = hasNewline && place.isTerminal
            let isRiskyPart = isSensitive || isShell || isMessagingSend || runsInTerminal || place.page == .unknown
            if !isRiskyPart, place.focus?.isRead == false { place.focus = nil } // nothing was judged by it

            if pastes {
                var approval: ApprovedConsent?
                if let approvedSet, place.page != .chat, place.page != .unknown, !(isSensitive && approvedSet.snapshot.operation != .password) {
                    await prepareKeyboard()
                    try await ensureKeyboardTarget()
                    try await verifyLiveAppMatches(approvedSet.snapshot)
                    approval = approvedSet
                } else if ConsentGuard.shouldConfirm(action: action, isRisky: isRiskyPart,
                                                     confirmEveryChange: settings.confirmEveryChange) {
                    let op: ConsentOperation = isSensitive ? .password
                        : (isMessagingSend ? .send : (place.page == .unknown ? .submit : .type))
                    let request = ConsentCaptureRequest(
                        operation: op,
                        operationDetail: L10n.format("risk.consent.type_into", front?.name ?? L10n.tr("risk.app_fallback")),
                        rawOperationPayload: "paste:\(part)",
                        isRisky: isRiskyPart,
                        salt: ConsentGuard.newSalt(),
                        axElement: field.element,
                        typedText: part,
                        typedTextIsSensitive: isSensitive,
                        isKeyAction: true,
                        isBrowserChatSend: place.page == .chat && op == .send,
                        replacesFieldText: isSet,
                        leavesWindowUnread: place.isTerminal,
                        notes: questionNotes(at: place)
                    )
                    let approved = try await requestLiveConsent(request, generation: gen) { [isTerminal = place.isTerminal] _ in
                        .text(text, runsInTerminal: isTerminal)
                    }
                    isBound = true
                    await prepareKeyboard()
                    try await ensureKeyboardTarget()
                    try await verifyLiveAppMatches(approved.snapshot)
                    approval = approved
                } else {
                    if hasNewline { try await askOwedQuestion(gen) }
                    await prepareKeyboard()
                    try await ensureKeyboardTarget()
                }
                try Task.checkCancellation()
                if isSet, index == 0 { try await requireSameFocus(field) }
                try await typeInput(part, field: field, isBound: isBound, place: place, approval: approval, generation: gen)
                continue
            }

            // Non-paste segment ending with a newline: type the text before the newline first (after
            // consent if required), then check the live Return target right before pressing Return.
            if let newline = part.firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
                let before = String(part[..<newline])
                if !before.isEmpty {
                    let beforeShell = RiskGate.dangerousShellText(before) != nil
                    let beforeRisky = isSensitive || beforeShell
                    let coveredBySet = setAlreadyCoveredInitialPart && index == 0
                        && !(isSensitive && approvedSet?.snapshot.operation != .password)
                    if coveredBySet, let approvedSet {
                        await prepareKeyboard()
                        try await ensureKeyboardTarget()
                        try await verifyLiveAppMatches(approvedSet.snapshot)
                        try await verifyLiveConsent(approvedSet, generation: gen)
                    } else if ConsentGuard.shouldConfirm(action: action, isRisky: beforeRisky,
                                                         confirmEveryChange: settings.confirmEveryChange) {
                        let op: ConsentOperation = isSensitive ? .password : .type
                        let request = ConsentCaptureRequest(
                            operation: op,
                            operationDetail: L10n.format("risk.consent.type_into", front?.name ?? L10n.tr("risk.app_fallback")),
                            rawOperationPayload: "type:\(before)",
                            isRisky: beforeRisky,
                            salt: ConsentGuard.newSalt(),
                            axElement: field.element,
                            typedText: before,
                            typedTextIsSensitive: isSensitive,
                            isKeyAction: true,
                            leavesWindowUnread: place.isTerminal,
                            notes: questionNotes(at: place)
                        )
                        let approved = try await requestLiveConsent(request, generation: gen) { _ in .text(text) }
                        isBound = true
                        await prepareKeyboard()
                        try await ensureKeyboardTarget()
                        try await verifyLiveAppMatches(approved.snapshot)
                        try await verifyLiveConsent(approved, generation: gen)
                    } else {
                        await prepareKeyboard()
                        try await ensureKeyboardTarget()
                    }
                    try Task.checkCancellation()
                    if isSet, index == 0 { try await requireSameFocus(field) }
                    try await typeInput(before, field: field, isBound: isBound, place: place, generation: gen)
                    await settle(Self.keySettle)
                }
                await prepareKeyboard()
                try await ensureKeyboardTarget()
                try Task.checkCancellation()
                // Live check right before the Return that ends this part (handles messaging send,
                // newly-enabled default buttons, warning dialogs, and confirmEveryChange).
                for key in part[newline...] {
                    let name = key == "\t" ? "tab" : "return"
                    let judged = try await approveKey(KeyCombo(key: name), typedTail: String(key), isSensitiveField: isSensitive,
                                                      runsCommand: RiskGate.dangerousShellText(text) != nil, generation: gen)
                    try Task.checkCancellation()
                    try await typeInput(String(key), field: field, isBound: isBound, place: judged.place, approval: judged.approval, generation: gen)
                    await settle(Self.keySettle)
                }
            } else {
                let coveredBySet = setAlreadyCoveredInitialPart && index == 0
                    && !(isSensitive && approvedSet?.snapshot.operation != .password)
                if coveredBySet, let approvedSet {
                    await prepareKeyboard()
                    try await ensureKeyboardTarget()
                    try await verifyLiveAppMatches(approvedSet.snapshot)
                    try await verifyLiveConsent(approvedSet, generation: gen)
                } else if ConsentGuard.shouldConfirm(action: action, isRisky: isRiskyPart,
                                                     confirmEveryChange: settings.confirmEveryChange) {
                    let op: ConsentOperation = isSensitive ? .password : .type
                    let request = ConsentCaptureRequest(
                        operation: op,
                        operationDetail: L10n.format("risk.consent.type_into", front?.name ?? L10n.tr("risk.app_fallback")),
                        rawOperationPayload: "type:\(part)",
                        isRisky: isRiskyPart,
                        salt: ConsentGuard.newSalt(),
                        axElement: field.element,
                        typedText: part,
                        typedTextIsSensitive: isSensitive,
                        isKeyAction: true
                    )
                    let approved = try await requestLiveConsent(request, generation: gen) { _ in .text(text) }
                    isBound = true
                    await prepareKeyboard()
                    try await ensureKeyboardTarget()
                    try await verifyLiveAppMatches(approved.snapshot)
                    try await verifyLiveConsent(approved, generation: gen)
                } else {
                    await prepareKeyboard()
                    try await ensureKeyboardTarget()
                }
                try Task.checkCancellation()
                if isSet, index == 0 { try await requireSameFocus(field) }
                try await typeInput(part, field: field, isBound: isBound, place: place, generation: gen)
            }
            // Text went in with the user's yes: that field needs no further question about an earlier Tab.
            if Self.hasText(part), field.security == .unknown { field.security = .notSecure }
            if let last = part.last, last == "\t" || last.isNewline {
                lastNote = FocusNote(field: field, key: last == "\t" ? "\t" : "\n", text: textBefore, inserted: part.utf16.count)
                try checkCurrent(gen) // a stopped action notes nothing
                focusBeforeKey = lastNote // now, because a "no" to the next part ends this action
            } else {
                lastNote = nil
            }
        }
        await settle(Self.typeSettle)
    }

    /// Whether `text` has anything besides Tabs and Returns.
    private static func hasText(_ text: String) -> Bool {
        text.contains { $0 != "\t" && !$0.isNewline }
    }

    /// The activity line for `key`. Characters that go (or, after a Tab or Return, may go) into a password field
    /// or a field of unknown kind are never shown.
    private func keyDescription(_ combos: [KeyCombo], areKnown: Bool, generation gen: Int) async throws -> String {
        let names = L10n.format("executor.activity.key", combos.map(\.displayName).joined(separator: " "))
        guard areKnown, combos.contains(where: { $0.typesCharacter && $0.key != "space" }) else { return names }
        await prepareKeyboard()
        try await ensureKeyboardTarget()
        let field = try await focusForText(generation: gen)
        let hides = field.isPassword || field.security == .unknown || combos.contains { $0.focusMovingKey != nil }
        return hides ? L10n.tr("executor.activity.type_unknown") : names
    }

    /// Presses `combos` in order, each one on its own: the key before it has landed, `approveKey` judges where this one would
    /// go now, and `confirmPlace` looks once more right before it.
    /// Every key that enters text (a character or a paste) reads the focused field first: a password field
    /// stops the action, a field of unknown kind asks, and the field is read once more right before the key.
    /// The user's own instant commands (`byUser`, "paste") are not the model's keys and skip that.
    /// Every consecutive risky shortcut gets its own fresh capture, approval, and re-verification.
    private func pressCheckingLiveTargets(_ combos: [KeyCombo], byUser: Bool, generation gen: Int) async throws {
        for (index, combo) in combos.enumerated() {
            if index > 0 {
                // What the previous key changed (app, window, tab, focus) has to show before this one is judged.
                await settle(Self.switchesPlace(combos[index - 1]) ? Self.switchSettle : Self.keySettle)
                try Task.checkCancellation()
            }
            let entersText = combo.entersText && !byUser
            // Every Tab of the model, each repeat too, is pressed on its own: the next key or action first
            // sees where it went.
            let tabs = combo.tabsToAnotherField && !byUser
            await prepareKeyboard()
            try await ensureKeyboardTarget()
            try Task.checkCancellation()
            // Before the checks, so that nothing comes between them and the key.
            try await noteFocus(before: [combo], generation: gen)
            var textField: ActuationAX.FocusedField?
            if entersText {
                let field = try await focusForText(generation: gen)
                try refusePassword(field)
                textField = field
            }
            let judged = try await approveKey(combo, textField: textField, byUser: byUser, generation: gen)
            if let clipboard = judged.clipboard, env.clipboard() != clipboard { throw ExecutorError.consentStopped(.changed) }
            if let textField {
                try await validateText(into: textField, isBound: judged.approval != nil, pastes: combo.pastes, place: judged.place,
                                       generation: gen)
            } else {
                try await confirmPlace(judged.place)
            }
            try await confirmApproval(judged.approval, at: judged.place, clipboard: judged.clipboard, generation: gen)
            // Nothing is awaited from here until the key.
            let pressesEachRepeat = combo.repeatCount > 1
                && (judged.isRisky || judged.place.focus?.page != nil || LiveKeyCheck.isGuarded(combo) || entersText || tabs
                    || settings.confirmEveryChange)
            let single = KeyCombo(modifiers: combo.modifiers, key: combo.key, repeatCount: 1)
            await pressInput([pressesEachRepeat ? single : combo])
            if entersText, combo.typesCharacter { hasSentText = true }
            noteTerminalKey(combo, field: textField, at: judged.place)
            if pressesEachRepeat {
                for _ in 1..<combo.repeatCount {
                    await settle(Self.keySettle)
                    try Task.checkCancellation()
                    try await pressCheckingLiveTargets([single], byUser: byUser, generation: gen)
                }
            }
        }
    }

    /// Whether `combo` may bring another app, window or tab forward (⌘Tab, ⌘`, ⌃Tab, ⌘1, ⇧⌘], ⌘W). That takes longer than a key.
    private static func switchesPlace(_ combo: KeyCombo) -> Bool {
        guard combo.modifiers.contains(.command) || combo.modifiers.contains(.control) else { return false }
        return ["tab", "`", "[", "]", "n", "t", "w"].contains(combo.key) || (combo.key.count == 1 && combo.key.allSatisfy(\.isNumber))
    }

    /// Judges one key, also the Return for a line break in typed text (`typedTail`), by where it would go now, and asks before
    /// it presses a risky button, accepts a warning dialog, sends a message, runs or pastes into a terminal line, is a guarded
    /// shortcut (quit, log out, Finder delete), goes to a web page without a readable address or a field of unknown kind, or
    /// when `confirmEveryChange` is on. Stops when the live target can't be verified. The key may go only to the returned place,
    /// and only after `confirmPlace` and `confirmApproval`.
    private func approveKey(_ combo: KeyCombo, textField: ActuationAX.FocusedField? = nil, byUser: Bool = false,
                            typedTail: String? = nil, isSensitiveField: Bool = false, runsCommand: Bool = false,
                            generation gen: Int) async throws -> JudgedKey {
        var place = await lookAtPlace { bundleID in
            RiskGate.isTerminal(bundleID: bundleID) || (Self.isBrowser(bundleID) && RiskGate.returnSendsInChat(combo))
        }
        try Task.checkCancellation()
        place.mayChooseMenuItem = !byUser && ["return", "keypadenter", "space"].contains(combo.key)
        try refuseTerminalMenuKey(at: place)
        let bundleID = place.app?.bundleID
        let appName = place.app?.name ?? L10n.tr("risk.app_fallback")
        let kindUnknown = textField?.security == .unknown
        let runsLine = RiskGate.runsTerminalLine(combo, bundleID: bundleID)
        let pastesInTerminal = combo.pastes && !byUser && place.isTerminal
        let riskyOperation = RiskGate.riskyShortcutOperation(combo, bundleID: bundleID, appName: place.app?.name,
                                                             inBrowserChat: place.page == .chat)
        let pageUnknown = place.page == .unknown && !byUser
        // The browser answered, but reports no focused element.
        let hasNoFocus = pageUnknown && place.focus?.isRead == true && place.focus?.element == nil
        var keyQuestion: LiveKeyCheck.Question?
        var keyTarget: KeyTarget?
        if LiveKeyCheck.isGuarded(combo) {
            // Also in a terminal and without a focus: a yes to "run the line" must not press a dialog's Delete unseen.
            guard let target = await env.keyTarget(combo.key) else { throw ExecutorError.consentStopped(.unverifiable) }
            keyQuestion = LiveKeyCheck.question(key: combo.key, target: target, appName: appName)
            keyTarget = (combo.key, target)
            try Task.checkCancellation()
        }
        let isRisky = riskyOperation != nil || keyQuestion != nil || kindUnknown || pastesInTerminal || pageUnknown
        if !isRisky, place.focus?.isRead == false { place.focus = nil } // nothing was judged by it
        // ⌃Y inserts what the terminal itself has cut, not the clipboard.
        let clipboard = pastesInTerminal && combo.key == "v" ? env.clipboard() : nil
        guard ConsentGuard.shouldConfirm(action: .key([combo]), isRisky: isRisky,
                                         confirmEveryChange: settings.confirmEveryChange) else {
            // Text before its Return does nothing yet, and neither does a Tab in it.
            if !byUser, typedTail != "\t", try await askOwedQuestion(gen) {
                await prepareKeyboard()
                try await ensureKeyboardTarget()
                return try await approveKey(combo, textField: textField, byUser: byUser, typedTail: typedTail,
                                            isSensitiveField: isSensitiveField, runsCommand: runsCommand, generation: gen)
            }
            return JudgedKey(place: place)
        }

        let operation = keyQuestion?.operation ?? riskyOperation
            ?? (kindUnknown ? .password : (pastesInTerminal ? .type : (pageUnknown ? .submit : .shortcut)))
        let detail: String
        if kindUnknown, combo.typesCharacter {
            // The character itself may be part of a secret: the question names only the app.
            detail = L10n.format("risk.consent.type_into", appName)
        } else if clipboard != nil {
            detail = L10n.format("risk.consent.terminal_paste", appName)
        } else if runsLine {
            detail = L10n.format("risk.consent.terminal_run", appName)
        } else {
            detail = L10n.format("risk.consent.shortcut_key", KeyCombo(modifiers: combo.modifiers, key: combo.key).displayName)
        }
        // Only for what runs or pastes a line; quit, close and other shortcuts keep the strict rules. A risky button in a
        // terminal's dialog is judged like one anywhere else.
        let leavesWindowUnread = keyQuestion == nil && (runsLine || pastesInTerminal || hasNoFocus)
        var notes = leavesWindowUnread || pageUnknown ? questionNotes(at: place) : []
        if let clipboard {
            let hides = textField.map(Self.isSensitive) ?? false
            notes = (hides ? [L10n.tr("risk.consent.note.clipboard_secret")] : clipboard.notes) + notes
        } else if pastesInTerminal {
            notes.insert(L10n.tr("risk.consent.note.yank_unknown"), at: 0)
        }
        let modifiers = combo.modifiers.map(\.rawValue).sorted().joined(separator: "+")
        let request = ConsentCaptureRequest(
            operation: operation,
            operationDetail: detail,
            rawOperationPayload: ["key:\(modifiers)+\(combo.key)", typedTail ?? "", typedText(at: place) ?? "",
                                  clipboard.map { "\($0.changeCount):\($0.digest?.base64EncodedString() ?? "")" } ?? ""].joined(separator: "|"),
            isRisky: isRisky,
            salt: ConsentGuard.newSalt(),
            axElement: place.focus?.element,
            typedText: typedTail,
            typedTextIsSensitive: isSensitiveField,
            isKeyAction: true,
            keyName: combo.key,
            // ⌘Return and ⌃Return send in any app and always needed a readable recipient and message.
            isBrowserChatSend: place.page == .chat && operation == .send && !isSensitiveField
                && Set(combo.modifiers).isDisjoint(with: [.command, .control]),
            leavesWindowUnread: leavesWindowUnread,
            notes: notes
        )
        let approved = try await requestLiveConsent(request, generation: gen, keyTarget: keyTarget) {
            [keyTarget, inBrowserChat = place.page == .chat] snapshot in
            .key(combo, target: keyTarget?.target, bundleID: bundleID, appName: appName, inBrowserChat: inBrowserChat,
                 runsCommand: runsCommand, snapshot: snapshot)
        }
        await prepareKeyboard()
        try await ensureKeyboardTarget()
        try await verifyLiveAppMatches(approved.snapshot)
        return JudgedKey(place: place, isRisky: isRisky, approval: approved, clipboard: clipboard)
    }

    // MARK: Where the keys go

    /// The app in front, and with `readsFocus` for its bundle also the window, the focused element and the pages around it.
    private func lookAtPlace(readsFocus: (String?) -> Bool) async -> KeyPlace {
        var place = KeyPlace(app: env.frontmostApp())
        let bundleID = place.app?.bundleID
        if readsFocus(bundleID) { place.focus = await env.keyFocus(Self.isBrowser(bundleID)) }
        return place
    }

    /// The last look right before a key or text, whether or not there was a question: `place` must still be what is in front.
    /// The app is read last, and the caller posts the event without another `await`.
    private func confirmPlace(_ place: KeyPlace) async throws {
        if let focus = place.focus {
            let now = await env.keyFocus(focus.page != nil)
            try Task.checkCancellation()
            guard focus.isRead, now.isRead else { throw ExecutorError.consentStopped(.unverifiable) }
            guard now.isSame(as: focus) else { throw ExecutorError.consentStopped(.changed) }
        }
        try confirmApp(of: place)
    }

    /// After `confirmPlace`, the last step before a key or paste the user approved: what the question showed (conversation,
    /// recipients, draft) is read again and must be the same. Then only checks that need no `await`, and the event.
    private func confirmApproval(_ approval: ApprovedConsent?, at place: KeyPlace, clipboard: ActuationClipboard? = nil,
                                 generation gen: Int) async throws {
        if let approval {
            try await verifyLiveConsent(approval, generation: gen)
            try confirmApp(of: place)
        }
        if let clipboard, env.clipboardChangeCount() != clipboard.changeCount { throw ExecutorError.consentStopped(.changed) }
    }

    /// `confirmApp` for keys that select or delete what is there: like text, they need a known process.
    private func confirmProcess(of place: KeyPlace) throws {
        try confirmApp(of: place)
        guard let pid = place.app?.pid, pid > 0 else { throw ExecutorError.consentStopped(.unverifiable) }
    }

    private func confirmApp(of place: KeyPlace) throws {
        try checkInstantKeyTarget()
        try refuseTerminalMenuKey(at: place)
        guard let was = place.app, let now = env.frontmostApp() else { throw ExecutorError.consentStopped(.unverifiable) }
        guard now.pid == was.pid, now.bundleID == was.bundleID else { throw ExecutorError.consentStopped(.changed) }
        // Two apps without a process number look the same. Their bundle is enough for a harmless key; text and everything
        // risky is refused there (`validateText`, the consent snapshot).
        guard now.pid > 0 || (place.focus == nil && now.bundleID != nil) else { throw ExecutorError.consentStopped(.unverifiable) }
    }

    /// Only a tab and plain line breaks may be among the characters typed into a terminal: the others act as keys there.
    private func refuseControlCharacters(in text: String, bundleID: String?) throws {
        guard RiskGate.isTerminal(bundleID: bundleID), RiskGate.hasControlCharacters(text) else { return }
        throw ExecutorError.failed("text for a terminal must not contain control characters (only tab and line breaks); use `key` for keys such as escape or ctrl+c")
    }

    /// What the question says about a terminal line that can't be checked, or a page without a readable address.
    private func questionNotes(at place: KeyPlace) -> [String] {
        if place.page == .unknown { return [L10n.tr("risk.consent.note.page_unknown")] }
        guard place.isTerminal else { return [] }
        guard let typed = typedText(at: place) else { return [L10n.tr("risk.consent.note.terminal_unknown")] }
        return [L10n.format("risk.consent.note.terminal_typed", ConsentGuard.preview(typed)), L10n.tr("risk.consent.note.terminal_rest")]
    }

    // MARK: What Hyperglide typed in a terminal

    private func terminalLineIndex(at place: KeyPlace) -> Int? {
        terminalLines.firstIndex { line in
            guard line.pid == place.app?.pid else { return false }
            guard let element = line.element, let other = place.focus?.element else {
                return line.element == nil && place.focus?.element == nil
            }
            return CFEqual(element, other)
        }
    }

    /// Nil when it isn't known; `fallback` when nothing was typed there since the last Return.
    private func typedText(at place: KeyPlace, or fallback: String? = nil) -> String? {
        guard let index = terminalLineIndex(at: place) else { return fallback }
        return terminalLines[index].text
    }

    private func setTerminalLine(_ text: String?, at place: KeyPlace) {
        if let index = terminalLineIndex(at: place) {
            terminalLines[index].text = text
        } else if let pid = place.app?.pid {
            terminalLines.append(TerminalLine(pid: pid, element: place.focus?.element, text: text))
        }
    }

    private func endTerminalLine(at place: KeyPlace) {
        if let index = terminalLineIndex(at: place) { terminalLines.remove(at: index) }
    }

    private func noteTerminalKey(_ combo: KeyCombo, field: ActuationAX.FocusedField?, at place: KeyPlace) {
        guard place.isTerminal else { return }
        let isReturn = combo.modifiers.isEmpty && (combo.key == "return" || combo.key == "keypadenter")
        if isReturn || (combo.modifiers == [.control] && (combo.key == "j" || combo.key == "m")) {
            endTerminalLine(at: place)
        } else if combo.modifiers.isEmpty, combo.typesCharacter, let field, !Self.isSensitive(field),
                  let line = typedText(at: place, or: "") {
            setTerminalLine(line + (combo.key == "space" ? " " : combo.key), at: place)
        } else if !(combo.modifiers == [.command] && ["c", "n", "t", "tab", "`"].contains(combo.key)) { // these leave the line alone
            setTerminalLine(nil, at: place)
        }
    }

    private func breakTerminalLines(ofApp pid: Int32?) {
        for index in terminalLines.indices where terminalLines[index].pid == pid { terminalLines[index].text = nil }
    }

    private func forgetTerminalLines() {
        for index in terminalLines.indices { terminalLines[index].text = nil }
    }

    /// The focus after the Tab or Return in `note`. When the key probably moved focus (a Tab, or Return in
    /// a single-line field, as in a two-step sign-in), polls until it changes, because apps (web views
    /// especially) update their accessibility focus a frame or more later. Return keeps the focus in a
    /// multi-line text area, so that gets a single quick read.
    ///
    /// By default the last reading counts when no new field shows in time. With the questions in
    /// `FocusRules` on, a Tab, or a Return in a single-line field, then leaves the kind unknown, so text
    /// after it asks first: the app may just be slow, and the text would go into a password field. That also
    /// asks where the key really keeps the focus (a chat or search field after Return), except for an indent
    /// in a text area (`showsInsertedTab`). When no focus was readable before the key there is nothing to
    /// compare, and the new reading counts as it is.
    private func focusedField(after note: FocusNote) async -> ActuationAX.FocusedField {
        let previous = note.field
        let mayMoveFocus = note.key == "\t" || previous.role == kAXTextFieldRole || previous.role == kAXComboBoxRole
        // A key before this one that never seemed to land stays open, whatever this one is.
        let isOpen = mayMoveFocus || previous.security == .unknown
        let polls = mayMoveFocus && !note.hasWaited
        let deadline = env.uptime() + Self.focusMoveTimeout.actuationMilliseconds / 1_000
        var field: ActuationAX.FocusedField
        repeat {
            if polls { await settle(Self.focusPoll) }
            field = await env.focusedField()
            if !field.isSameElement(as: previous), !isOpen || field.element != nil || previous.element == nil { return field }
            if await showsInsertedTab(field, since: note) { return field }
        } while polls && env.uptime() < deadline && !Task.isCancelled
        let asks = note.key == "\t" ? focusRules.asksAfterTabThatKeptFocus
            : mayMoveFocus && focusRules.asksAfterReturnThatKeptFocus
        let staysOpen = previous.security == .unknown
            && (focusRules.asksAfterTabThatKeptFocus || focusRules.asksAfterReturnThatKeptFocus)
        if asks || staysOpen, field.security == .notSecure { field.security = .unknown }
        return field
    }

    /// Splits text after each Tab and Return: `"user\t\tcity\n"` → `["user\t", "\t", "city\n"]`.
    private static func focusParts(of text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if character == "\t" || character == "\n" || character == "\r" || character == "\r\n" {
                parts.append(current)
                current = ""
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// The text up to the first Tab or Return, for descriptions: later parts may go into a
    /// password field and are described when they are typed.
    private static func firstPart(of text: String) -> String {
        focusParts(of: text).first ?? text
    }

    /// The activity line for typing `text` into `field`; text bound for a field that is (or may
    /// be) a password field is never shown.
    private static func typeDescription(_ text: String, into field: ActuationAX.FocusedField) -> String {
        switch field.security {
        case .secure: return L10n.tr("executor.activity.type_secure")
        case .unknown: return L10n.tr("executor.activity.type_unknown")
        case .notSecure: return L10n.format("executor.activity.type_text", text.truncatedForDisplay(40))
        }
    }

    // MARK: - Targets

    /// Where `target` is now, for a click or `set`: a button or field whose live state says it is
    /// disabled is refused (acting on it would do nothing), after up to `ElementCheck.enabledWait` for
    /// it to turn enabled (a Next button that the text just typed enables can lag behind). An enabled
    /// or unreadable control costs nothing extra.
    private func resolveEnabled(_ target: Target) async throws -> ResolvedTarget {
        var refusal: String?
        let resolved = try await ElementCheck.untilEnabled { () -> ResolvedTarget? in
            do {
                return try resolve(target, requireEnabled: true)
            } catch let disabled as DisabledTarget {
                refusal = disabled.message
                return nil
            }
        }
        try Task.checkCancellation()
        guard let resolved else { throw ExecutorError.failed(refusal ?? "the target is disabled; look again") }
        return resolved
    }

    /// Where `target` is now. With `requireEnabled`, a button or field whose live state says it is
    /// disabled throws `DisabledTarget`.
    private func resolve(_ target: Target, requireEnabled: Bool = false) throws -> ResolvedTarget {
        switch target {
        case .element(let id):
            guard let element = resolver.resolve(elementID: id), let frame = currentFrame(of: element) else {
                throw ExecutorError.failed(Self.goneMessage(id))
            }
            guard let point = Self.onScreenPoint(in: frame) else {
                throw ExecutorError.failed("#\(id) is off screen; scroll it into view or look again")
            }
            try verify(element, id: id, at: point, requireEnabled: requireEnabled)
            return ResolvedTarget(point: point, element: element)
        case .point(let canvasPoint):
            let point = resolver.currentCanvas.toScreen(canvasPoint)
            guard ScreenGeometry.screen(containingQuartz: point) != nil else {
                throw ExecutorError.failed("\(Self.pointText(canvasPoint)) is outside the screen")
            }
            return ResolvedTarget(point: point, element: nil)
        }
    }

    /// Refuses to act on `#id` when it is no longer what the model saw: its role changed, its label changed in
    /// a way that matters (a "Cancel" that became "Delete": the risk gate judged the old label), it is a
    /// disabled button or field (with `requireEnabled`), or another window, sheet or app now covers it (the
    /// click would land on that instead). Reads that fail are not refusals.
    private func verify(_ element: ResolvedElement, id: Int, at point: CGPoint, requireEnabled: Bool) throws {
        guard let axElement = element.axElement else { return }
        if let live = env.elementIdentity(axElement) {
            if requireEnabled,
               let refusal = ElementCheck.disabledRefusal(role: live.role ?? element.info.role, enabled: live.enabled,
                                                          id: id, label: live.label ?? element.info.label) {
                throw DisabledTarget(message: refusal)
            }
            if let role = live.role, !role.isEmpty, !element.info.role.isEmpty, role != element.info.role {
                throw ExecutorError.failed("#\(id) changed since you looked (it is now a different kind of element); look again")
            }
            if let label = live.label,
               ElementCheck.labelChangeMatters(role: element.info.role, old: element.info.label, new: label) {
                throw ExecutorError.failed("#\(id) changed from “\(element.info.label.truncatedForDisplay(30))” to “\(label.truncatedForDisplay(30))”; look again")
            }
        } else if settings.confirmEveryChange || RiskGate.riskyLabel(element.info) != nil {
            throw ExecutorError.consentStopped(.unverifiable)
        }
        switch env.coverage(point, axElement, element.pid) {
        case .coveredByApp(let name):
            throw ExecutorError.failed("#\(id) is covered by \(name); look again")
        case .coveredByWindow(let title):
            throw ExecutorError.failed("#\(id) is covered by \(title.map { "the window “\($0.truncatedForDisplay(30))”" } ?? "another window"); look again")
        case .coveredBySheet:
            throw ExecutorError.failed("#\(id) is behind an open sheet; use the sheet's buttons or close it, then look again")
        case .clear, .unknown:
            return
        }
    }

    /// The element's live frame from its AX handle (falling back to the observed frame); nil when
    /// the element is gone or has no size.
    private func currentFrame(of element: ResolvedElement) -> CGRect? {
        var frame = element.info.frame
        if let axElement = element.axElement {
            switch env.currentFrame(axElement) {
            case .frame(let live): frame = live
            case .gone: return nil
            case .unavailable: break
            }
        }
        return frame.width > 0 && frame.height > 0 ? frame : nil
    }

    /// The frame's center if it is on a display, else the center of its largest visible part.
    private static func onScreenPoint(in frame: CGRect) -> CGPoint? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if ScreenGeometry.screen(containingQuartz: center) != nil { return center }
        var best = CGRect.null
        for screen in NSScreen.screens {
            let visible = frame.intersection(ScreenGeometry.quartzFrame(of: screen))
            guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }
            if best.isNull || visible.width * visible.height > best.width * best.height { best = visible }
        }
        return best.isNull ? nil : CGPoint(x: best.midX, y: best.midY)
    }

    private func elementInfo(for target: Target) -> UIElementInfo? {
        guard case .element(let id) = target else { return nil }
        return resolver.resolve(elementID: id)?.info
    }

    /// `“Send”`, `button #12` (no label), `#12` (unknown) or `640,412`.
    private func phrase(for target: Target) -> String {
        switch target {
        case .element(let id):
            guard let info = resolver.resolve(elementID: id)?.info else { return "#\(id)" }
            let label = info.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { return "“\(label.truncatedForDisplay(32))”" }
            return L10n.format("executor.target.unnamed", ObservationFormatter.roleName(info.role, subrole: info.subrole), String(id))
        case .point(let point):
            return Self.pointText(point)
        }
    }

    private static func pointText(_ point: CGPoint) -> String {
        "\(Int(point.x.rounded())),\(Int(point.y.rounded()))"
    }

    private static func goneMessage(_ id: Int) -> String {
        "#\(id) is no longer on screen; look again"
    }

    private static func clickVerb(button: MouseButton, count: Int) -> String {
        switch (button, count) {
        case (.right, _): return L10n.tr("executor.activity.right_click")
        case (.middle, _): return L10n.tr("executor.activity.middle_click")
        case (.left, 2): return L10n.tr("executor.activity.double_click")
        case (.left, 3...): return L10n.tr("executor.activity.triple_click")
        case (.left, _): return L10n.tr("executor.activity.click")
        }
    }

    private static func scrollDescription(dx: Int, dy: Int) -> String {
        if dy != 0 {
            return L10n.format(dy > 0 ? "executor.activity.scroll_down" : "executor.activity.scroll_up", String(abs(dy)))
        }
        return L10n.format(dx > 0 ? "executor.activity.scroll_right" : "executor.activity.scroll_left", String(abs(dx)))
    }

    // MARK: - Annotations

    private func resolveAnnotation(_ annotation: Annotation) throws -> ResolvedAnnotation {
        let canvas = resolver.currentCanvas
        var rect: CGRect?
        var targetInfo: UIElementInfo?
        if let canvasRect = annotation.rect {
            rect = canvas.toScreen(canvasRect.standardized)
        } else if let target = annotation.target {
            switch target {
            case .element(let id):
                guard let element = resolver.resolve(elementID: id), let frame = currentFrame(of: element) else {
                    throw ExecutorError.failed(Self.goneMessage(id))
                }
                rect = frame
                targetInfo = element.info
            case .point(let canvasPoint):
                let point = canvas.toScreen(canvasPoint)
                let r = Self.pointAnnotationRadius
                rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
            }
        }
        let label = annotation.label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let missing = label?.isEmpty != false
        let caption = missing ? Self.caption(for: annotation.kind, control: targetInfo) : label
        return ResolvedAnnotation(kind: annotation.kind, rect: rect,
                                  points: annotation.points.map { canvas.toScreen($0) },
                                  label: caption, color: Self.color(named: annotation.color),
                                  elementID: targetInfo?.id, usesFallbackLabel: missing)
    }

    /// Use short control names, never field contents, selected text or document text.
    private static func caption(for kind: Annotation.Kind, control: UIElementInfo?) -> String? {
        guard kind != .note, kind != .path else { return nil }
        if let control {
            if control.isSecure || control.isTextInput { return L10n.tr("overlay.caption.text_field") }
            switch control.role {
            case "AXButton", "AXPopUpButton", "AXMenuItem", "AXMenuBarItem", "AXCheckBox",
                 "AXRadioButton", "AXSwitch", "AXSlider", "AXTab":
                let name = control.label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !name.isEmpty, name.count <= 48, !name.contains("@"), !name.contains("://") { return name }
            default: break
            }
        }
        return L10n.tr(kind == .box || kind == .highlight ? "overlay.caption.this_area" : "overlay.caption.here")
    }

    /// Named system colors or `#RRGGBB` / `#RGB`; nil (overlay default) otherwise.
    private static func color(named raw: String?) -> NSColor? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty else {
            return nil
        }
        switch name {
        case "red": return .systemRed
        case "orange": return .systemOrange
        case "yellow": return .systemYellow
        case "green": return .systemGreen
        case "blue": return .systemBlue
        case "purple": return .systemPurple
        case "pink": return .systemPink
        case "white": return .white
        case "black": return .black
        case "gray", "grey": return .systemGray
        case "cyan": return .systemCyan
        case "teal": return .systemTeal
        case "indigo": return .systemIndigo
        case "brown": return .systemBrown
        case "mint": return .systemMint
        default: break
        }
        guard name.hasPrefix("#") else { return nil }
        var hex = String(name.dropFirst())
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit), let value = UInt32(hex, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255,
                       alpha: 1)
    }

    // MARK: - Live consent

    private static func isBrowser(_ bundleID: String?) -> Bool {
        bundleID.map(KnownApps.browserBundleIDs.contains) ?? false
    }

    /// True when the immediately following queued action is guaranteed to run its own live-consent
    /// prompt, so showing a separate static/model `.confirm` first would ask the user twice.
    /// Never waives live consent: the next action unconditionally captures, asks, and re-verifies.
    private func shouldCoalesceConfirm(withNext next: Action?) -> Bool {
        guard let next else { return false }
        if settings.confirmEveryChange && next.isExternalChange { return true }
        guard case let .key(combos) = next else {
            // Text is judged in parts between its Tabs, so what the whole of it would ask may never be asked.
            if case let .type(text) = next, text.contains("\t") { return false }
            if case let .set(_, text) = next, text.contains("\t") { return false }
            return RiskGate.riskQuestion(for: next, screen: resolver.lastObservation, openedApp: nil) != nil
        }
        // Only the first key: the ones before a risky key would go out without any question, and may bring up another app.
        guard let first = combos.first else { return false }
        if RiskGate.riskQuestion(for: .key([first]), screen: resolver.lastObservation, openedApp: nil) != nil { return true }
        let front = env.frontmostApp()
        return RiskGate.riskyShortcutOperation(first, bundleID: front?.bundleID, appName: front?.name) != nil
            || (first.pastes && RiskGate.isTerminal(bundleID: front?.bundleID))
    }

    /// Asks the model's question that was left to this action, when the action, judged live, has none of its own. Everything
    /// that was judged has to be looked at again afterwards. Returns whether it asked.
    @discardableResult
    private func askOwedQuestion(_ gen: Int) async throws -> Bool {
        guard let owed = owedQuestion, owed.generation == gen else { return false }
        try await askUser(owed.message, answer: owed.answer, source: .model, generation: gen)
        return true
    }

    /// Captures the live target & fields, fails closed when unverifiable, and asks the user once.
    /// `answer`: how this question may be approved, judged by what was just read. What it was judged by before that
    /// (`keyTarget`, `recheck`) must still be the same: otherwise the button would speak of one thing and the yes cover another.
    private func requestLiveConsent(_ request: ConsentCaptureRequest, generation gen: Int, keyTarget: KeyTarget? = nil,
                                    recheck: () async throws -> Void = {},
                                    answer: (ConsentSnapshot) -> ConsentAnswer) async throws -> ApprovedConsent {
        if request.isBrowserChatSend { await settle(Self.chatSettle) }
        let initial = await env.captureSnapshot(request)
        try Task.checkCancellation()
        guard gen == generation else { throw CancellationError() }
        guard case let .verified(snapshot) = initial else {
            if case let .unverifiable(reason) = initial { throw ExecutorError.consentStopped(reason) }
            throw ExecutorError.consentStopped(.unverifiable)
        }
        if snapshot.isUnverifiable {
            throw ExecutorError.consentStopped(.unverifiable)
        }
        try await requireSameKeyTarget(keyTarget)
        try await recheck()
        try checkCurrent(gen)
        let structured = ConsentGuard.prompt(for: snapshot)
        try await askUser(structured.flatText, answer: answer(snapshot), prompt: structured, generation: gen)
        return ApprovedConsent(snapshot: snapshot, request: request, approvedAt: env.uptime(), keyTarget: keyTarget)
    }

    private func requireSameKeyTarget(_ was: KeyTarget?) async throws {
        guard let was else { return }
        guard let now = await env.keyTarget(was.key) else { throw ExecutorError.consentStopped(.unverifiable) }
        guard now.isSame(as: was.target) else { throw ExecutorError.consentStopped(.changed) }
    }

    /// Judges a click or a drop again. Only a button counts: the text of anything else may change on its own.
    private func requireSameRisk(_ was: ClickRisk, for resolved: ResolvedTarget, originalTarget: Target, button: MouseButton) async throws {
        let now = await liveClickRisk(for: resolved, originalTarget: originalTarget, button: button)
        if was.hit != nil, now.hit == nil { throw ExecutorError.consentStopped(.unverifiable) }
        func label(_ risk: ClickRisk) -> String? {
            risk.target.flatMap { RiskGate.committingRoles.contains($0.role) ? $0.label : nil }
        }
        guard now.isRisky == was.isRisky, now.operation == was.operation, label(now) == label(was),
              DropLook.same(now.enclosing?.element, was.enclosing?.element) else { throw ExecutorError.consentStopped(.changed) }
    }

    /// Re-reads the live target & fields using the approved snapshot's salt and stops the action
    /// and queue without retrying if anything changed, expired, or cannot be verified.
    private func verifyLiveConsent(_ approved: ApprovedConsent, generation gen: Int) async throws {
        try Task.checkCancellation()
        guard gen == generation else { throw CancellationError() }
        try await requireSameKeyTarget(approved.keyTarget)
        try checkCurrent(gen)
        var recheck = approved.request
        recheck.salt = approved.snapshot.salt
        recheck.looksForDialog = false
        let live = await env.captureSnapshot(recheck)
        try Task.checkCancellation()
        guard gen == generation else { throw CancellationError() }
        if let reason = ConsentGuard.verify(approved: approved.snapshot, live: live,
                                            approvedAt: approved.approvedAt, now: env.uptime(),
                                            window: Self.approvalWindow) {
            throw ExecutorError.consentStopped(reason)
        }
    }

    /// Checks that the frontmost app still matches the approved snapshot's app PID and bundle ID.
    private func verifyLiveAppMatches(_ snapshot: ConsentSnapshot) async throws {
        guard let nowFront = env.frontmostApp() else {
            throw ExecutorError.consentStopped(.unverifiable)
        }
        switch KeyboardTarget.liveAppMatch(expectedPID: snapshot.target.pid,
                                           expectedBundle: snapshot.target.bundleID,
                                           frontPID: nowFront.pid,
                                           frontBundle: nowFront.bundleID,
                                           ownPID: env.ownPID()) {
        case .match:
            return
        case .changed:
            throw ExecutorError.consentStopped(.changed)
        case .unverifiable:
            throw ExecutorError.consentStopped(.unverifiable)
        }
    }

    /// Re-verifies that the target browser and open snapshot still match before loading a URL.
    private func verifyOpenTarget(_ approved: ApprovedConsent, expectedBrowserPID: pid_t, generation gen: Int) async throws {
        try Task.checkCancellation()
        guard let nowFront = env.frontmostApp(), nowFront.pid == expectedBrowserPID else {
            throw ExecutorError.consentStopped(.changed)
        }
        try await verifyLiveConsent(approved, generation: gen)
    }

    /// Asks the user; throws `.declined` on "no", or `CancellationError` if the queue was
    /// cancelled while the question was up. Callers never reuse approval across actions.
    private func askUser(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt? = nil,
                         source: ConsentSource = .app, generation gen: Int) async throws {
        owedQuestion = nil
        let approved = await delegate?.executorNeedsConfirmation(message, answer: answer, prompt: prompt, source: source) ?? false
        guard gen == generation, !Task.isCancelled else { throw CancellationError() }
        guard approved else { throw ExecutorError.declined(message) }
    }
}

private extension Action {
    /// Kind name for logs (never includes typed text or labels).
    var actuationKind: String {
        switch self {
        case .click: return "click"
        case .move: return "move"
        case .drag: return "drag"
        case .scroll: return "scroll"
        case .type: return "type"
        case .set: return "set"
        case .key: return "key"
        case .open: return "open"
        case .wait: return "wait"
        case .look: return "look"
        case .say: return "say"
        case .annotate: return "annotate"
        case .clearAnnotations: return "clear"
        case .confirm: return "confirm"
        case .done: return "done"
        }
    }
}

private extension Duration {
    var actuationMilliseconds: Double {
        let parts = components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}
