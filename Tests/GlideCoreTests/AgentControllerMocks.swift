import CoreGraphics
import XCTest
@testable import GlideCore

@MainActor
final class MockSession: ClaudeSessioning {
    var eventHandler: ((ClaudeEvent) -> Void)?
    var terminationHandler: ((String?) -> Void)?
    var isRunning = false
    var startError: Error?
    var keepsEarlierScreens = true
    /// Another account than the conversation was launched with, until the next launch.
    var accountHasChanged = false
    /// Nothing tells the account: it only may have changed once something was sent.
    var accountIsUnknown = false
    private var hasMessages = false
    var accountMayHaveChanged: Bool { accountHasChanged || (accountIsUnknown && hasMessages) }
    private(set) var sent: [(text: String, image: Data?)] = []
    private(set) var interrupts = 0
    private(set) var restarts = 0
    private(set) var starts = 0

    var sentTexts: [String] { sent.map(\.text) }

    func start() throws {
        if let startError { throw startError }
        if !isRunning { starts += 1 }
        isRunning = true
    }

    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        try start()
        sent.append((text, imageJPEG))
        hasMessages = true
    }

    func interrupt() { interrupts += 1 }

    func restart(config: ClaudeLaunchConfig?) throws {
        if let startError { throw startError }
        restarts += 1
        isRunning = true
        forgetConversation()
    }

    func shutdown() {
        isRunning = false
        forgetConversation()
    }

    private func forgetConversation() {
        accountHasChanged = false
        hasMessages = false
    }

    func push(_ events: ClaudeEvent...) {
        for event in events { eventHandler?(event) }
    }

    /// A complete streamed reply: message_start, one delta per chunk, message_stop, assistant copy, result.
    func reply(_ chunks: String..., result: TurnResult = .ok) {
        push(.messageStart)
        for chunk in chunks { push(.textDelta(chunk)) }
        push(.messageStop, .assistant(text: chunks.joined(), synthetic: false), .result(result))
    }
}

extension TurnResult {
    static let ok = TurnResult(isError: false, subtype: "success", text: "", durationMs: 10)
    static let interrupted = TurnResult(isError: true, subtype: "error_during_execution", terminalReason: "interrupted")
}

@MainActor
final class MockPerception: Perceiving {
    var elementCount = 20
    var menuItems = 0
    /// Labels by element id (default "Button N").
    var labels: [Int: String] = [:]
    /// Ids of elements shown as disabled.
    var disabled: Set<Int> = []
    var accessibilityAvailable = true
    var screenRecordingAvailable = true
    /// false: the app in front is kept out of pictures. Counts for looks that start afterwards.
    var givesPictures = true
    /// The front app every observation reports.
    var appName = "TestApp"
    var pid: Int32 = 0
    /// When set, every observation has this window title (so a screen can look unchanged).
    var fixedWindowTitle: String?
    /// When set, the window title of the nth observation (1-based), e.g. to change the screen on a later look.
    var windowTitleForCall: ((Int) -> String)?
    /// `includeScreenshot` of every call.
    private(set) var calls: [Bool] = []
    /// When true, `observe(screenshotIf:)` is one pass that decides on the screenshot after reading, as the
    /// real perception layer does (its call is recorded as whether it took one). Otherwise the protocol's
    /// default (a second observation with a screenshot) runs.
    var singlePassScreenshotIf = false
    /// Calls whose task had been cancelled by the time they returned.
    private(set) var cancelledCalls = 0
    /// When true, the next observe() suspends until `release()`.
    var holdNext = false
    private var held: CheckedContinuation<Void, Never>?

    var isHolding: Bool { held != nil }

    func observe(includeScreenshot: Bool) async -> ScreenObservation {
        calls.append(includeScreenshot)
        let n = calls.count, givesPicture = givesPictures
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
        }
        if Task.isCancelled { cancelledCalls += 1 }
        var menu: [UIElementInfo] = []
        for index in 0..<menuItems {
            let frame = CGRect(x: CGFloat(10 * index), y: 0, width: 10, height: 10)
            menu.append(UIElementInfo(id: 100 + index, role: "AXMenuBarItem", label: "Menu\(index)", frame: frame, isMenuBarItem: true))
        }
        var rest: [UIElementInfo] = []
        for index in 0..<elementCount {
            let id: Int = index + 1
            let label: String = labels[id] ?? "Button \(id)"
            let frame = CGRect(x: 20, y: CGFloat(30 * index), width: 40, height: 20)
            let enabled: Bool = !disabled.contains(id)
            rest.append(UIElementInfo(id: id, role: "AXButton", label: label, frame: frame, enabled: enabled))
        }
        let title: String = windowTitleForCall?(n) ?? fixedWindowTitle ?? "Window \(n)"
        return ScreenObservation(appName: appName, pid: pid, windowTitle: title, canvas: .unknown,
                                 elements: menu + rest,
                                 screenshotJPEG: includeScreenshot && screenRecordingAvailable && givesPicture ? Data([0xFF, 0xD8, 0xFF]) : nil,
                                 accessibilityAvailable: accessibilityAvailable,
                                 screenRecordingAvailable: screenRecordingAvailable)
    }

    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation {
        guard singlePassScreenshotIf else {
            let first = await observe(includeScreenshot: false)
            guard first.screenRecordingAvailable, needsScreenshot(first) else { return first }
            return await observe(includeScreenshot: true)
        }
        let givesPicture = givesPictures
        var observation = await observe(includeScreenshot: false)
        if screenRecordingAvailable, givesPicture, needsScreenshot(observation) {
            calls[calls.count - 1] = true
            observation.screenshotJPEG = Data([0xFF, 0xD8, 0xFF])
        }
        return observation
    }

    func release() {
        held?.resume()
        held = nil
    }

    /// `wholeDisplay` of every call that passed one.
    private(set) var wholeDisplayRequests: [Bool] = []

    func observe(includeScreenshot: Bool, wholeDisplay: Bool) async -> ScreenObservation {
        wholeDisplayRequests.append(wholeDisplay)
        return await observe(includeScreenshot: includeScreenshot)
    }

    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool,
                 wholeDisplay: Bool) async -> ScreenObservation {
        wholeDisplayRequests.append(wholeDisplay)
        return await observe(screenshotIf: needsScreenshot)
    }
}

@MainActor
final class MockExecutor: ActionExecuting {
    /// How often another AI took over the task.
    private(set) var handedOverCount = 0
    func modelHandedOver() { handedOverCount += 1 }
    weak var delegate: ActionExecutorDelegate?
    var isPaused = false
    /// Every action ever enqueued, in order.
    private(set) var enqueued: [Action] = []
    /// Whose task it is, as the loop said. An agent's task counts what its performed actions may have changed, and drops
    /// everything once it ended, as the app's executor does.
    private(set) var begun: TaskKind?
    var canRunAgentTasks = true
    private(set) var taskChange = TaskChange.no
    private(set) var taskIsOver = false
    var isFocusInPasswordField = false
    func begin(_ kind: TaskKind) -> Bool {
        guard kind == .own || canRunAgentTasks else { return false }
        begun = kind
        taskChange = .no
        taskIsOver = false
        return true
    }
    /// When set, the check of the password field waits for it.
    var passwordFieldGate: AsyncGate?
    private(set) var isCheckingPasswordField = false
    func focusIsInPasswordField() async -> Bool {
        isCheckingPasswordField = true
        await passwordFieldGate?.wait()
        return isFocusInPasswordField
    }
    /// The questions that came along with an action (`enqueue(_:askingFirst:)`).
    private(set) var askedFirst: [String] = []
    func enqueue(_ action: Action, askingFirst question: String) {
        askedFirst.append(question)
        enqueue(.confirm(question))
        enqueue(action)
    }
    private var dropsForAgent: Bool { if case .fromAgent? = begun { return taskIsOver } else { return false } }

    /// Actions actually performed during drain().
    private(set) var performed: [Action] = []
    private(set) var cancelCount = 0
    private var queue: [Action] = []
    var isIdle: Bool { queue.isEmpty }
    var isFrozen = false
    var stepLog = ActionStepLog()
    private(set) var freezeCount = 0
    private(set) var unfreezeCount = 0
    private(set) var resetStepLogCount = 0
    /// When set, `freeze()` suspends on this gate until opened.
    var freezeGate: AsyncGate?
    /// Optional hook called when `freeze()` starts (e.g. to simulate dismissing an open confirmation).
    var onFreezeStarted: (() -> Void)?
    var pendingFeedback: [String] = []
    /// What the executor reports as the app its last `open` brought forward.
    var openedAppPID: Int32?
    /// The next action that touches the UI fails with this message, and the rest of the batch is
    /// dropped as the real executor does (`BatchDrop`).
    var failNext: String?
    /// Called after each performed action, before the next one.
    var didPerform: ((Action) -> Void)?
    private var batchDrop = BatchDrop()

    private(set) var instantActions: [Action] = []

    func enqueueInstant(_ action: Action) {
        instantActions.append(action)
        enqueue(action)
    }

    func enqueue(_ action: Action) {
        guard !isFrozen, !dropsForAgent else { return }
        enqueued.append(action)
        if batchDrop.isDropping {
            batchDrop.drop(action)
            return
        }
        queue.append(action)
    }

    /// Runs the queue immediately (confirm asks the delegate; say reports to it).
    func drain() async {
        while !queue.isEmpty {
            let action = queue.removeFirst()
            let cancelsBefore = cancelCount
            delegate?.executorWillPerform(action, description: action.shortDescription)
            guard cancelCount == cancelsBefore else { return } // As the app's executor: the action is abandoned.
            switch action {
            case let .confirm(message):
                let approved = await delegate?.executorNeedsConfirmation(message) ?? false
                guard approved else {
                    queue.removeAll()
                    return
                }
            case let .say(text):
                delegate?.executorDidSay(text)
            default:
                if action.touchesUI, let message = failNext {
                    failNext = nil
                    pendingFeedback.append(message)
                    batchDrop.start(.failed(action.shortDescription), dropping: queue)
                    queue.removeAll()
                    delegate?.executorDidFail(action, error: message)
                    continue
                }
            }
            performed.append(action)
            if case let .fromAgent(app)? = begun { taskChange = max(taskChange, action.change(in: app)) }
            didPerform?(action)
        }
    }

    func cancelAll() {
        cancelCount += 1
        queue.removeAll()
        batchDrop = BatchDrop()
    }

    func freeze() async {
        freezeCount += 1
        isFrozen = true
        queue.removeAll()
        onFreezeStarted?()
        if let gate = freezeGate {
            await gate.wait()
        }
    }

    func unfreeze() {
        unfreezeCount += 1
        isFrozen = false
    }

    func resetStepLog() {
        resetStepLogCount += 1
        stepLog.reset()
    }

    private(set) var taskEndedCount = 0
    func taskEnded() {
        taskEndedCount += 1
        if case .fromAgent? = begun, taskIsOver { XCTFail("the end of an agent's task was reported twice") }
        taskIsOver = true
        isFrozen = false
        stepLog.reset()
    }

    func takeFeedback() -> [String] {
        if let note = batchDrop.takeNote() { pendingFeedback.append(note) }
        defer { pendingFeedback.removeAll() }
        return pendingFeedback
    }
}

@MainActor
final class MockUI: AgentUI {
    private(set) var phases: [AgentPhase] = []
    private(set) var activities: [String?] = []
    private(set) var said: [String] = []
    /// Every `agentSaying`, in order, and what of it is still on show.
    private(set) var saying: [String?] = []
    private(set) var preview: String?
    private(set) var errors: [String] = []
    private(set) var metrics: [TurnMetrics] = []
    private(set) var tasks: [String] = []
    private(set) var questions: [String] = []
    var confirmAnswer = true
    /// How each of `questions` could be approved.
    private(set) var answers: [ConsentAnswer] = []
    func agentConfirm(_ question: String, answer: ConsentAnswer) async -> Bool {
        answers.append(answer)
        return await agentConfirm(question)
    }

    func agentPhaseChanged(_ phase: AgentPhase) { phases.append(phase) }
    func agentActivity(_ text: String?) { activities.append(text) }
    func agentSaid(_ text: String) {
        said.append(text)
        preview = nil
    }
    func agentSaying(_ text: String?) {
        saying.append(text)
        preview = text
    }
    func agentError(_ text: String) { errors.append(text) }
    /// Called while a question is up.
    var onConfirm: (() -> Void)?
    var onConfirmAsync: ((String) async -> Bool)?
    func agentConfirm(_ question: String) async -> Bool {
        questions.append(question)
        onConfirm?()
        if let onConfirmAsync { return await onConfirmAsync(question) }
        return confirmAnswer
    }
    func agentMetrics(_ metrics: TurnMetrics) { self.metrics.append(metrics) }
    func agentTaskStarted(_ instruction: String) { tasks.append(instruction) }
    private(set) var notSent: [String] = []
    func agentInstructionNotSent(_ instruction: String) { notSent.append(instruction) }
    private(set) var missingPermissions: [(requirement: PermissionRequirement, instruction: String?)] = []
    func agentMissingPermission(_ requirement: PermissionRequirement, instruction: String?) {
        missingPermissions.append((requirement, instruction))
    }
    /// `unsent` of every `agentConnectionChanged`.
    private(set) var connectionChanges: [String?] = []
    func agentConnectionChanged(unsent: String?) { connectionChanges.append(unsent) }

    private(set) var handoverOffers: [HandoverOffer] = []
    private(set) var handoverReadinessUpdates: [HandoverReadinessState] = []
    private(set) var handoverNotices: [HandoverNotice] = []
    private(set) var handoverSubstitutions: [HandoverSubstitution?] = []
    private(set) var dismissedConfirmations = 0
    var handoverChoice: HandoverChoice = .stop
    var onAskHandover: ((HandoverOffer) async -> HandoverChoice)?

    func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice {
        handoverOffers.append(offer)
        if let onAskHandover { return await onAskHandover(offer) }
        return handoverChoice
    }

    func agentHandoverReadinessChanged(_ state: HandoverReadinessState) {
        handoverReadinessUpdates.append(state)
    }

    func agentHandoverStatus(_ notice: HandoverNotice) {
        handoverNotices.append(notice)
    }

    func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?) {
        handoverSubstitutions.append(substitution)
    }

    func agentDismissConfirmation() {
        dismissedConfirmations += 1
    }
}

/// Holds whoever waits until a test opens it.
@MainActor
final class AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// Polls `condition` while letting main-actor tasks and main-queue blocks run. Returns as soon as it holds, so the
/// long limit costs a passing test nothing and leaves a slow CI machine room to start a process.
@MainActor
func waitUntil(timeout: TimeInterval = 20, _ message: @autoclosure () -> String = "condition",
               file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline {
            XCTFail("Timed out waiting for \(message())", file: file, line: line)
            return
        }
        try? await Task.sleep(for: .milliseconds(2))
    }
}

/// Lets queued main-actor work run (to check that something did *not* happen).
@MainActor
func settle(_ milliseconds: Int = 30) async {
    try? await Task.sleep(for: .milliseconds(milliseconds))
}
