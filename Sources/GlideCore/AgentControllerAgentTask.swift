import Foundation

/// Tasks from an agent outside Hyperglide: how one starts and how it ends.
///
/// The loop is the one the user's own tasks run in. Only the end differs: whatever ends the loop first says so through
/// `settleAgentTask`, which fixes the state and lets nothing more out to the system.
extension AgentController {

    /// The loop works, or worked last, on a task from an agent.
    public var isAgentTask: Bool { taskKind != .own }

    /// It was settled while the loop still waits for the rest of the model's turn (a plan limit).
    var agentTaskIsOver: Bool { isAgentTask && agentTask?.isRunning != true }

    /// Starts a task for an agent in `app`. The words go to the model only: no local or instant command looks at them.
    /// false: nothing started. Hyperglide is busy, no model may start, its plan limit is on (also when a successor stands in for
    /// the user's own tasks), or the executor has no gates for such a task.
    @discardableResult
    public func startAgentTask(_ instruction: String, app: TaskApp,
                               prepare: (@MainActor () async -> AgentTaskReason?)? = nil) -> Bool {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !phase.isBusy, pausedHandover == nil, isHandoverTransitionIdle,
              modelMayStart(settings()), !handoverIsModelSelectionInProgress(), !configuredModelIsLimited,
              executor.begin(.fromAgent(app: app)) else { return false }
        executor.resetStepLog()
        agentTask = AgentTask(app: app)
        taskKind = .fromAgent(app: app)
        shown = nil
        lastUnsent = nil
        runsInstantly = false
        ui.agentTaskStarted(text)
        phase = .starting
        guard let prepare else {
            startTask(text, allowInstant: false, kind: taskKind)
            return true
        }
        // Reserve the loop before returning the id. No observation until this copy is in front.
        generation += 1
        let gen = generation, connection = settings().connection
        lookTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let failure = await prepare()
            guard let self, generation == gen, !Task.isCancelled, !agentTaskIsOver else { return }
            lookTask = nil
            if let failure { return endAgentTask(failure) }
            guard ConnectionIdentity.continues(connection, settings().connection) else { return endAgentTask(.modelFailed) }
            guard !configuredModelIsLimited, !isSubstitutedOrHandingOver else { return endAgentTask(.planLimit) }
            agentTask?.didOpenApp()
            startTask(text, allowInstant: false, kind: taskKind)
        }
        return true
    }

    /// Ends the agent's task for a reason from outside the loop: a stop, the end of the channel or of the access, a locked Mac,
    /// a time limit, an app that is gone. Without such a task it does nothing.
    public func endAgentTask(_ reason: AgentTaskReason) {
        guard isAgentTask, phase.isBusy else { return }
        settleAgentTask(.because(reason))
        stop()
    }

    /// Fixes how the agent's task ended and what it changed. From here on nothing more goes out to the system. The first call
    /// counts; without a running agent's task it does nothing.
    /// `words`: what the model or the risk control ended it with, for the card. When it is the user's turn, there are always some.
    @discardableResult
    func settleAgentTask(_ end: AgentTaskEnd, words: String? = nil) -> AgentTask? {
        guard isAgentTask, agentTask?.isRunning == true else { return nil }
        // Before the change is read: a call under way is either over by the time this returns, or never starts.
        executor.cancelAll()
        let changed = executor.taskChange
        releaseExecutor(cancelling: false)
        let actual = end == .because(.appDenied) && !agentTaskMayControl() ? AgentTaskEnd.because(.accessEnded) : end
        let left = words ?? stepLeft(after: actual) // It reads the task, so not while that is being changed.
        agentTask?.end(actual, changed: changed, words: left)
        dropSayPreview()
        if let result = agentTask, let onAgentTaskEnd {
            agentTask = nil // The registry alone retains the answer.
            onAgentTaskEnd(result)
            return result
        }
        return agentTask
    }

    /// The limit an agent's task ran into, for the requests after it. Without a date until the turn's result brings one, and
    /// only while it is certain whose limit it is.
    func recordLimitOfAgentTask(_ provider: LimitedProvider, resetsAt: Date?) {
        let mark = handoverPrimaryAccountMark(provider)
        guard !session.accountMayHaveChanged, mark?.isUnknown != true else { return }
        handoverStore.recordLimit(for: provider, rawResetsAt: resetsAt, accountMark: mark)
    }

    /// The model wrote `done` and its check passed. With the cursor in a password field the next step is the user's.
    func acceptDone(generation gen: Int) async {
        guard gen == generation, !Task.isCancelled else { return }
        let isAtPassword = isAgentTask ? await executor.focusIsInPasswordField() : false
        guard gen == generation else { return }
        let passwordStep = isAgentTask && isAtPassword ? agentTask.map { AgentTaskStep.password.words(in: $0.app) } : nil
        let wasRunning = isAgentTask && agentTask?.isRunning == true
        finishTask(as: isAtPassword ? .because(.password) : .done)
        if wasRunning, let passwordStep { ui.agentSaid(passwordStep) }
    }

    /// The model wrote one of the other ends. Like `done` it waits for the commands before it, and one that failed takes it back;
    /// but it needs no look at the screen, so it counts at once, also while the model is still writing.
    func endWhenQueueIsDone(_ ending: AgentTaskEnding) {
        guard batchFailure == nil else { return }
        var checksField = false
        if case .confirm = ending { checksField = true }
        if executor.isIdle, !checksField { return end(with: ending, reason: ending.reason) } // Nothing to wait for.
        let gen = generation, sentAt = turn.sentAt
        Task { [weak self, executor] in
            await executor.drain()
            guard let self, gen == self.generation, sentAt == self.turn.sentAt, self.batchFailure == nil,
                  !self.agentTaskIsOver else { return }
            var reason = ending.reason
            if checksField, await executor.focusIsInPasswordField() { reason = .password }
            guard gen == self.generation, !self.agentTaskIsOver else { return }
            self.end(with: ending, reason: reason)
        }
    }

    private func end(with ending: AgentTaskEnding, reason: AgentTaskReason) {
        settleAgentTask(.because(reason), words: ending.words)
        stop()
        ui.agentSaid(ending.words)
    }

    /// The picture in the message just sent never reached the model, and no other will.
    func pictureWasNotRead() {
        guard isAgentTask, !agentTaskIsOver else { return }
        modelReadsNoPictures = true
        guard turn.answersPictureRequest else { return }
        turn.answersPictureRequest = false
        missingScreenshots += 1
        if missingScreenshots > 1 {
            settleAgentTask(.because(.screenUnreadable))
            stop()
        }
    }

    /// A step of an agent's task failed or was refused before it ran.
    func noteFailedStep(_ command: String, _ error: String) {
        guard isAgentTask else { return }
        failedStep = (command, error)
        askedAboutFailedStep = false // The answer was about an earlier one.
        turn.failedAStep = true
    }

    /// Looks again and sends the model `note` about its task instead of going on as usual.
    func lookAgain(with note: String, feedback: [String]) {
        stepCount += 1
        pendingBatch = []
        let gen = generation
        lookTask = Task { [weak self] in
            await self?.observeAndSend(.continuation(extraFeedback: feedback, note: note), wantScreenshot: false, generation: gen)
        }
    }

    /// The settings to look at the screen with. An app without screenshots, or a model that reads none, is as if the user had
    /// chosen "never".
    func settingsForLooking() -> AgentSettings {
        var current = settings()
        if case let .fromAgent(app) = taskKind, modelReadsNoPictures || !agentTaskAllowsScreenshots(app) { current.screenshotPolicy = .never }
        return current
    }

    /// Whether the model of an agent's task can get a picture of `observation`'s screen.
    func hasScreenshots(_ observation: ScreenObservation) -> Bool {
        settingsForLooking().screenshotPolicy != .never && observation.screenRecordingAvailable
    }

    /// A successor never takes over a task from an agent.
    func policyForTask(_ provider: LimitedProvider) -> HandoverPolicy {
        isAgentTask ? HandoverPolicy(mode: .stop) : handoverPolicy(provider)
    }

    private var configuredModelIsLimited: Bool {
        guard let provider = LimitedProvider(modelID: handoverConfiguredModelID() ?? settings().model) else { return false }
        return activePlanLimit(for: provider) != nil
    }

    private func stepLeft(after end: AgentTaskEnd) -> String? {
        guard case .because(let reason) = end, reason.state == .yourTurn, let app = agentTask?.app else { return nil }
        return (reason == .password ? AgentTaskStep.password : .check(nil)).words(in: app)
    }

    /// The risk control stopped `action` of an agent's task: its target changed or can't be checked, or it is a password field.
    func settleAgentTask(stoppedAt action: Action, by message: String) -> AgentTask? {
        guard let app = agentTask?.app else { return nil }
        let reason = Self.reason(ofConsentStop: message)
        let step = reason == .password ? .password : AgentTaskStep.left(of: action, on: screenForGate).checked
        return settleAgentTask(.because(reason), words: step.words(in: app))
    }

    /// Whose turn it is after the risk control stopped a step with `message` (`ConsentGuard.isConsentStop`).
    static func reason(ofConsentStop message: String) -> AgentTaskReason {
        let first = message.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isNewline }
        let isPassword = ResolvedInterfaceLanguage.allCases.contains {
            first == L10n.tr(ConsentStopReason.password.localizationKey, language: $0)
        }
        return isPassword ? .password : .confirmation
    }
}
