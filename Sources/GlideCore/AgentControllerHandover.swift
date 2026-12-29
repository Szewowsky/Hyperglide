import Foundation
import os

private let handoverLog = Logger(subsystem: "app.hyperglide", category: "handover")

extension AgentController {

    // MARK: - Handover state machine types

    enum HandoverPhaseState {
        case idle
        case freezing(FreezingContext)
        case awaitingDecision(PendingHandover)
        case switching(PendingHandover)
        case runningSuccessor(ActiveTaskHandover)
    }

    enum PausedHandover {
        case freezing(FreezingContext)
        case resumeHandover(SavedHandoverResume)
    }

    struct SavedHandoverResume {
        var limitedProvider: LimitedProvider
        var limitRecord: PlanLimitRecord
        var primaryReason: String
        var policy: HandoverPolicy
        var successor: HandoverSuccessor
        var baselineIdentity: HandoverIdentity
        var confirmedIdentity: HandoverIdentity?
        var approvedChoice: HandoverChoice
        var approvedOnCard: Bool
        var isMidTask: Bool
        var viaUntilResetConsent: Bool
        var unsentInstruction: String?
    }

    enum NewTaskLimitAction {
        case continueNormalTask
        case continueNormalTaskOnSubstitute(ActiveTaskHandover)
        case handled
    }

    struct FreezingContext {
        var generation: Int
        var limitedProvider: LimitedProvider
        var freezeCompleted: Bool = false
        var receivedResult: TurnResult?
        var syntheticText: String?
    }

    struct PendingHandover {
        var generation: Int
        var limitedProvider: LimitedProvider
        var limitRecord: PlanLimitRecord
        var primaryReason: String
        var policy: HandoverPolicy
        var successor: HandoverSuccessor
        var baselineIdentity: HandoverIdentity
        var confirmedIdentity: HandoverIdentity?
        var approvedChoice: HandoverChoice?
        var approvedOnCard: Bool = false
        var isMidTask: Bool
        var isAutomatic: Bool
        var viaUntilResetConsent: Bool
        var unsentInstruction: String?
        var readinessState: HandoverReadinessState = .checking
        var readinessTask: Task<HandoverReadinessState, Never>?
        var cardTask: Task<Void, Never>?
        var cardTimeoutTask: Task<Void, Never>?
        var cardContinuation: CheckedContinuation<(HandoverChoice, HandoverDeclineReason?), Never>?
    }

    struct ActiveTaskHandover {
        var limitedProvider: LimitedProvider
        var limitRecord: PlanLimitRecord
        var primaryReason: String
        var successor: HandoverSuccessor
        var scope: HandoverSubstitution.Scope
    }

    // MARK: - Public handover inspection & invalidation API

    /// Providers currently held in use by an active or paused handover (predecessor until the card closes;
    /// successor from card display until the task ends, including while paused before switching).
    public var handoverConnectionsInUse: Set<String> {
        var providers: Set<String> = []
        switch handoverState {
        case .idle:
            break
        case let .freezing(ctx):
            providers.insert(ctx.limitedProvider.providerID)
        case let .awaitingDecision(pending):
            providers.insert(pending.limitedProvider.providerID)
            providers.insert(pending.successor.providerID)
        case let .switching(pending):
            providers.insert(pending.successor.providerID)
        case let .runningSuccessor(active):
            providers.insert(active.successor.providerID)
        }
        switch pausedHandover {
        case nil:
            break
        case let .freezing(ctx):
            providers.insert(ctx.limitedProvider.providerID)
        case let .resumeHandover(saved):
            providers.insert(saved.successor.providerID)
        }
        return providers
    }

    var isHandoverTransitionIdle: Bool {
        if case .idle = handoverState { return true }
        return false
    }

    /// True while a handover confirmation card is visibly awaiting the user's button click.
    public var isHandoverCardOpen: Bool {
        if case let .awaitingDecision(pending) = handoverState,
           !pending.isAutomatic, pending.cardContinuation != nil {
            return true
        }
        return false
    }

    /// True while a handover is in progress or a substitute model is active (disables Shelf interpretation).
    public var isSubstitutedOrHandingOver: Bool {
        if activeSubstitution != nil || activeHandoverModelOverride != nil || pausedHandover != nil { return true }
        if case .idle = handoverState { return false }
        return true
    }

    /// Active plan-limit record for `provider`, if any (in memory only).
    public func activePlanLimit(for provider: LimitedProvider) -> PlanLimitRecord? {
        handoverStore.activeLimit(for: provider, currentAccountMark: handoverPrimaryAccountMark(provider))
    }

    /// Observes the current identities of any `.auto` successors (call at app launch and after settings/connection changes)
    /// so an in-session address, key, or account change before the first limit demotes `.auto` back to `.ask`.
    public func noteAutomaticSuccessorIdentities() {
        for provider in LimitedProvider.allCases {
            let policy = handoverPolicy(provider)
            let identity = policy.successor.flatMap { handoverSuccessorIdentity($0) }
            handoverStore.observeAutomaticIdentity(for: provider, policy: policy, currentIdentity: identity)
        }
    }

    /// Clears the in-memory plan limit and associated "until reset" consent for `provider` (manual model selection,
    /// sign-out, account change, or connection removal). Does not erase `.auto` baselines or demotion flags.
    public func clearPlanLimit(for provider: LimitedProvider) {
        handoverStore.clearLimit(for: provider)
        handoverLastPrimaryReasons.removeValue(forKey: provider)
        if !phase.isBusy, activeSubstitution?.limitedProvider == provider {
            clearActiveSubstitutionAndOverride(forceRestart: true)
        }
    }

    /// Clears any plan limit for `providerID`, invalidates consents/auto-baselines targeting it as a successor,
    /// and ends any active substitution if the user switched away to another configured model.
    public func clearPlanLimit(forProviderID providerID: String) {
        handoverStore.clearLimit(forProviderID: providerID)
        if let provider = LimitedProvider(providerID: providerID) {
            handoverLastPrimaryReasons.removeValue(forKey: provider)
        }
        if !phase.isBusy {
            let configuredProvider = handoverConfiguredModelID().map { LimitedProvider(modelID: $0)?.providerID } ?? nil
            if activeSubstitution?.limitedProvider.providerID == providerID
                || activeSubstitution?.successor.providerID == providerID
                || (activeSubstitution != nil && configuredProvider != activeSubstitution?.limitedProvider.providerID) {
                handoverStore.clearAllUntilResetConsents()
                clearActiveSubstitutionAndOverride(forceRestart: true)
            }
        }
    }

    /// Called when the user manually activates any model: clears the selected provider's limit (if limited)
    /// and ends any active substitution and "until reset" consent while keeping other providers' limit records.
    public func handleManualModelSelection(providerID: String) {
        if let provider = LimitedProvider(providerID: providerID) {
            handoverStore.clearLimit(for: provider)
            handoverLastPrimaryReasons.removeValue(forKey: provider)
        }
        handoverStore.clearAllUntilResetConsents()
        if !phase.isBusy, activeSubstitution != nil || activeHandoverModelOverride != nil {
            clearActiveSubstitutionAndOverride(forceRestart: true)
        }
    }

    /// Called when a provider's address, key, or account changes: revokes "until reset" consents
    /// targeting it as successor and demotes `.auto` back to `.ask`.
    public func notifySuccessorConnectionChanged(providerID: String) {
        handoverStore.invalidateSuccessor(providerID: providerID)
        if !phase.isBusy, activeSubstitution?.successor.providerID == providerID {
            clearActiveSubstitutionAndOverride(forceRestart: true)
        }
        noteAutomaticSuccessorIdentities()
    }

    /// Reconciles active substitution when a setting changes while idle (e.g. picking a third model or leaving `.auto`), so the bar
    /// never names an AI that would no longer take the next task.
    public func reconcileSubstitutionAfterSettingsChange() {
        noteAutomaticSuccessorIdentities()
        guard !phase.isBusy, activeSubstitution != nil || activeHandoverModelOverride != nil else { return }
        let configuredModel = handoverConfiguredModelID() ?? settings().model
        let configuredLimited = LimitedProvider(modelID: configuredModel)
        if configuredLimited != activeSubstitution?.limitedProvider {
            handoverStore.clearAllUntilResetConsents()
            clearActiveSubstitutionAndOverride(forceRestart: true)
            return
        }
        if let active = activeSubstitution, active.scope == .untilReset {
            let policy = handoverPolicy(active.limitedProvider)
            let current = handoverStore.activeUntilResetSubstitution(for: active.limitedProvider, policy: policy)
            if current == nil {
                clearActiveSubstitutionAndOverride(forceRestart: true)
            } else if current?.successor != active.successor {
                reconcileSubstitutionWhenIdle(keepUntilResetOverride: true) // Another AI was chosen in Settings.
            }
        }
    }

    // MARK: - Policy helper

    private func hasEligibleSuccessor(for provider: LimitedProvider) -> Bool {
        let policy = policyForTask(provider)
        guard policy.mode != .stop, let successor = policy.successor else { return false }
        return successor.providerID != provider.providerID
    }

    // MARK: - Handling plan-limit signals during a running task

    /// Early signal from Codex (`usageLimit`) before `account/rateLimits/read` returns the reset date.
    /// Freezes the executor immediately so no further queued action starts while waiting for the date.
    func handlePlanLimitDetected() {
        guard acceptingStream, phase.isBusy else { return }

        // If already running on a Codex successor, freeze the queue immediately while Codex reads its rate limits
        // (no second handover will start; the upcoming `.result` will report both reasons).
        if case .runningSuccessor = handoverState {
            let gen = generation
            startFreezeTask(generation: gen, notifyCompletion: false)
            return
        }

        guard case .idle = handoverState else { return }
        let runningModel = launchSettings?.model ?? settings().model
        guard let limitedProvider = LimitedProvider(modelID: runningModel) else { return }
        // An agent's task ends here. The rest of the turn is only waited for because it brings the date of the reset.
        if isAgentTask {
            settleAgentTask(.because(.planLimit))
            recordLimitOfAgentTask(limitedProvider, resetsAt: nil)
            limitAwaitingDate = limitedProvider
        }

        let hasSuccessor = hasEligibleSuccessor(for: limitedProvider)
        if hasSuccessor, session.accountMayHaveChanged || connectionHasChanged(beforeSending: true) {
            endTaskAfterConnectionChange()
            return
        }

        let gen = generation
        let context = FreezingContext(generation: gen, limitedProvider: limitedProvider)
        handoverState = .freezing(context)
        if hasSuccessor {
            ui.agentHandoverStatus(.finishingCurrentStep)
            ui.agentActivity(HandoverMessages.finishingStepMessage)
        }

        startFreezeTask(generation: gen, notifyCompletion: true)
    }

    private func startFreezeTask(generation gen: Int, notifyCompletion: Bool) {
        handoverFreezeTask?.cancel()
        handoverFreezeTask = Task { [weak self, executor] in
            // Guard BEFORE calling freeze so a cancelled task never leaves the executor frozen for the next task.
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            await executor.freeze()
            guard !Task.isCancelled, gen == self.generation else {
                if executor.isFrozen { executor.unfreeze() }
                return
            }
            if notifyCompletion {
                self.handoverFreezeCompleted(generation: gen)
            }
        }
    }

    /// Captures a `.result` arriving while the task was paused during `.freezing` (e.g. Codex reading rate limits).
    /// Returns `true` if the paused handover consumed the result.
    func handleResultWhileHandoverPaused(_ result: TurnResult, syntheticText: String?) -> Bool {
        guard case var .freezing(ctx) = pausedHandover else { return false }
        if case let .planLimit(rawResetsAt) = result.errorKind {
            // Record the limit immediately (when the account is reliable) so even a Stop during pause remembers it.
            let accountMark = handoverPrimaryAccountMark(ctx.limitedProvider)
            if !session.accountMayHaveChanged && !result.endedWithTheConnection && accountMark?.isUnknown != true {
                handoverStore.recordLimit(for: ctx.limitedProvider, rawResetsAt: rawResetsAt, accountMark: accountMark)
                handoverLastPrimaryReasons[ctx.limitedProvider] = resolvedTurnErrorMessage(result, syntheticText: syntheticText)
            }
            ctx.receivedResult = result
            ctx.syntheticText = syntheticText
            ctx.freezeCompleted = true
            pausedHandover = .freezing(ctx)
            return true
        }
        // Non-limit result (e.g. connection_lost, interrupted) arrived while paused: drop paused freeze and handle normally.
        pausedHandover = nil
        return false
    }

    /// Called from `handleResult` when a turn finishes with `.planLimit` (or any result while `.freezing`).
    /// Returns `true` if the handover state machine consumed the result.
    func handleHandoverTurnResult(_ result: TurnResult, syntheticText: String?) -> Bool {
        limitAwaitingDate = nil // This is that turn's result.
        // 1. If we were already freezing (after Codex `.planLimitDetected`) and a NON-limit result arrived
        //    (Stop, connection_lost, account change, auth error, etc.), abort freezing and fall back to normal handling.
        if case var .freezing(ctx) = handoverState {
            guard case .planLimit = result.errorKind else {
                handoverFreezeTask?.cancel()
                handoverFreezeTask = nil
                handoverState = .idle
                if executor.isFrozen { executor.unfreeze() }
                if agentTaskIsOver { // The turn ended well after all, but the task was settled by the sign of the limit.
                    failTurn(result, syntheticText: syntheticText)
                    return true
                }
                return false
            }
            if hasEligibleSuccessor(for: ctx.limitedProvider),
               result.endedWithTheConnection || session.accountMayHaveChanged
                || connectionHasChanged(beforeSending: true) {
                abortHandoverTransition(keepUntilResetOverride: false)
                let refused = result.terminalReason == TurnResult.connectionLostReason ? nil : returnableInstruction
                endTaskAfterConnectionChange(result.text ?? ConnectionIdentity.changedMessage, refused: refused,
                                             saysSo: result.terminalReason != TurnResult.connectionUnavailableReason)
                return true
            }
            ctx.receivedResult = result
            ctx.syntheticText = syntheticText
            handoverState = .freezing(ctx)
            if ctx.freezeCompleted || !hasEligibleSuccessor(for: ctx.limitedProvider) {
                if !hasEligibleSuccessor(for: ctx.limitedProvider) {
                    handoverFreezeTask?.cancel()
                    handoverFreezeTask = nil
                    if executor.isFrozen { executor.unfreeze() }
                }
                continueHandoverAfterFreezeAndResult(ctx)
            }
            return true
        }

        // 2. Only `.planLimit` enters handover from `.idle` or `.runningSuccessor`.
        guard case let .planLimit(rawResetsAt) = result.errorKind else {
            // If we are running on a successor and it failed for any non-limit error, report both reasons.
            if case let .runningSuccessor(active) = handoverState, result.isError {
                if result.endedWithTheConnection {
                    return false
                }
                let successorReason = resolvedTurnErrorMessage(result, syntheticText: syntheticText)
                failWithBothReasons(primaryReason: active.primaryReason,
                                    successorName: active.successor.providerName,
                                    successorReason: successorReason,
                                    limitedProvider: active.limitedProvider,
                                    limitRecord: active.limitRecord)
                return true
            }
            return false
        }

        // 3. One handover per task: if the successor itself hit a plan limit, record its limit and report both reasons.
        if case let .runningSuccessor(active) = handoverState {
            handoverFreezeTask?.cancel()
            handoverFreezeTask = nil
            if let successorLimited = LimitedProvider(providerID: active.successor.providerID) {
                let accountMark = handoverPrimaryAccountMark(successorLimited)
                handoverStore.recordLimit(for: successorLimited, rawResetsAt: rawResetsAt, accountMark: accountMark)
                handoverLastPrimaryReasons[successorLimited] = resolvedTurnErrorMessage(result, syntheticText: syntheticText)
            }
            let successorReason = resolvedTurnErrorMessage(result, syntheticText: syntheticText)
            failWithBothReasons(primaryReason: active.primaryReason,
                                successorName: active.successor.providerName,
                                successorReason: successorReason,
                                limitedProvider: active.limitedProvider,
                                limitRecord: active.limitRecord)
            return true
        }

        // 4. Primary provider hit a plan limit (e.g. Claude, where `.planLimitDetected` is not sent ahead of `.result`).
        let runningModel = launchSettings?.model ?? settings().model
        guard let limitedProvider = LimitedProvider(modelID: runningModel) else {
            return false // API keys and OpenCode have no plan limits in this version.
        }

        // Without an eligible successor (the default in ticket 03, or mode == .stop):
        // record the limit if the account is reliable, emit `.limitReachedNoSuccessor` when mode != .stop so the UI
        // shows "Choose who takes over", and fall back directly to today's exact error path without waiting for freeze.
        guard hasEligibleSuccessor(for: limitedProvider) else {
            if !result.endedWithTheConnection && !session.accountMayHaveChanged {
                let accountMark = handoverPrimaryAccountMark(limitedProvider)
                if accountMark?.isUnknown != true {
                    handoverStore.recordLimit(for: limitedProvider, rawResetsAt: rawResetsAt, accountMark: accountMark)
                    handoverLastPrimaryReasons[limitedProvider] = resolvedTurnErrorMessage(result, syntheticText: syntheticText)
                    if policyForTask(limitedProvider).mode != .stop {
                        ui.agentHandoverStatus(.limitReachedNoSuccessor(limitedProvider: limitedProvider))
                    }
                }
            }
            return false
        }

        // With an eligible successor: check predecessor account FIRST (spec step 4) before recording limit or freezing.
        if result.endedWithTheConnection || session.accountMayHaveChanged
            || connectionHasChanged(beforeSending: true) {
            abortHandoverTransition(keepUntilResetOverride: false)
            let refused = result.terminalReason == TurnResult.connectionLostReason ? nil : returnableInstruction
            endTaskAfterConnectionChange(result.text ?? ConnectionIdentity.changedMessage, refused: refused,
                                         saysSo: result.terminalReason != TurnResult.connectionUnavailableReason)
            return true
        }

        let gen = generation
        let context = FreezingContext(
            generation: gen,
            limitedProvider: limitedProvider,
            freezeCompleted: false,
            receivedResult: result,
            syntheticText: syntheticText
        )
        handoverState = .freezing(context)
        ui.agentHandoverStatus(.finishingCurrentStep)
        ui.agentActivity(HandoverMessages.finishingStepMessage)

        startFreezeTask(generation: gen, notifyCompletion: true)
        return true
    }

    private func handoverFreezeCompleted(generation gen: Int) {
        handoverFreezeTask = nil
        guard gen == generation, case var .freezing(ctx) = handoverState else { return }
        ctx.freezeCompleted = true
        handoverState = .freezing(ctx)
        if ctx.receivedResult != nil {
            continueHandoverAfterFreezeAndResult(ctx)
        }
    }

    private func continueHandoverAfterFreezeAndResult(_ ctx: FreezingContext) {
        guard ctx.generation == generation, let result = ctx.receivedResult else { return }

        let policy = policyForTask(ctx.limitedProvider)
        let hasSuccessor = policy.mode != .stop && policy.successor != nil
            && policy.successor?.providerID != ctx.limitedProvider.providerID

        // Re-verify predecessor account after freeze completed (only alters path when a successor is configured).
        if hasSuccessor, session.accountMayHaveChanged || connectionHasChanged(beforeSending: true) {
            abortHandoverTransition(keepUntilResetOverride: false)
            endTaskAfterConnectionChange()
            return
        }

        let rawResetsAt: Date?
        if case let .planLimit(date) = result.errorKind {
            rawResetsAt = date
        } else {
            rawResetsAt = nil
        }

        let accountMark = handoverPrimaryAccountMark(ctx.limitedProvider)
        let primaryReason = resolvedTurnErrorMessage(result, syntheticText: ctx.syntheticText)
        let limitRecord: PlanLimitRecord
        if !result.endedWithTheConnection && !session.accountMayHaveChanged && accountMark?.isUnknown != true {
            limitRecord = handoverStore.recordLimit(
                for: ctx.limitedProvider,
                rawResetsAt: rawResetsAt,
                accountMark: accountMark
            )
            handoverLastPrimaryReasons[ctx.limitedProvider] = primaryReason
        } else {
            let current = now()
            let trusted = PlanLimitReset.trustedDate(rawResetsAt, now: current)
            let effective = trusted ?? PlanLimitReset.effectiveDate(nil, now: current)
            limitRecord = PlanLimitRecord(
                provider: ctx.limitedProvider,
                recordedAt: current,
                resetsAt: effective,
                resetDateIsTrusted: trusted != nil,
                accountMark: nil
            )
        }

        // Check policy BEFORE K4: without a successor (or in stop mode), show the primary limit error like today.
        let initialIdentity = policy.successor.flatMap { handoverSuccessorIdentity($0) }
        let decision = handoverStore.resolveDecision(
            for: ctx.limitedProvider,
            policy: policy,
            currentSuccessorIdentity: initialIdentity
        )

        switch decision {
        case .stopNoSuccessor:
            let unsent = takeUnsentHandoverAdditions()
            handoverState = .idle
            if !result.endedWithTheConnection && !session.accountMayHaveChanged
                && accountMark?.isUnknown != true && policy.mode != .stop {
                ui.agentHandoverStatus(.limitReachedNoSuccessor(limitedProvider: ctx.limitedProvider))
            }
            failTurn(result, syntheticText: ctx.syntheticText)
            if let unsent { ui.agentInstructionNotSent(unsent) }

        case .stopModeIsStop, .stopSelfSuccessor:
            let unsent = takeUnsentHandoverAdditions()
            handoverState = .idle
            if result.endedWithTheConnection {
                let refused = result.terminalReason == TurnResult.connectionLostReason ? nil : returnableInstruction
                let combinedRefused = refused.map { r in unsent.map { "\(r)\n\($0)" } ?? r } ?? unsent
                endTaskAfterConnectionChange(result.text ?? ConnectionIdentity.changedMessage, refused: combinedRefused,
                                             saysSo: result.terminalReason != TurnResult.connectionUnavailableReason)
            } else {
                failTurn(result, syntheticText: ctx.syntheticText)
                if let unsent { ui.agentInstructionNotSent(unsent) }
            }

        case let .stopSuccessorLimited(successor, _):
            let unsent = takeUnsentHandoverAdditions()
            handoverState = .idle
            let reason = LimitedProvider(providerID: successor.providerID).flatMap { handoverLastPrimaryReasons[$0] }
                ?? L10n.tr("agent.error.generic_model")
            failWithBothReasons(primaryReason: primaryReason,
                                successorName: successor.providerName,
                                successorReason: reason,
                                limitedProvider: ctx.limitedProvider,
                                limitRecord: limitRecord)
            if let unsent { ui.agentInstructionNotSent(unsent) }

        case let .proceedAutomatic(successor, viaConsent):
            // K4: Unknown outcome of a send/publish/pay/delete/submit step stops BEFORE sending anything.
            if stopForUnknownCriticalOutcomeIfNeeded(successor: successor) { return }
            beginHandoverDecisionAndReadiness(
                limitedProvider: ctx.limitedProvider,
                limitRecord: limitRecord,
                primaryReason: primaryReason,
                policy: policy,
                successor: successor,
                isMidTask: true,
                isAutomatic: true,
                viaUntilResetConsent: viaConsent,
                approvedChoice: (viaConsent || policy.mode == .auto) ? .untilReset : .thisTaskOnly,
                unsentInstruction: nil
            )

        case let .askUser(successor):
            // K4: Unknown outcome of a send/publish/pay/delete/submit step stops BEFORE the card and BEFORE sending.
            if stopForUnknownCriticalOutcomeIfNeeded(successor: successor) { return }
            beginHandoverDecisionAndReadiness(
                limitedProvider: ctx.limitedProvider,
                limitRecord: limitRecord,
                primaryReason: primaryReason,
                policy: policy,
                successor: successor,
                isMidTask: true,
                isAutomatic: false,
                viaUntilResetConsent: false,
                approvedChoice: nil,
                unsentInstruction: nil
            )
        }
    }

    private func stopForUnknownCriticalOutcomeIfNeeded(successor: HandoverSuccessor) -> Bool {
        guard executor.stepLog.hasUnknownCriticalOutcome else { return false }
        let ops = executor.stepLog.unknownCriticalSteps.compactMap(\.consentOperation)
        let unsent = takeUnsentHandoverAdditions()
        handoverState = .idle
        ui.agentHandoverStatus(.unknownCriticalOutcome(operations: ops, successor: successor))
        endTaskWithError(HandoverMessages.unknownCriticalOutcomeMessage(for: ops))
        if let unsent { ui.agentInstructionNotSent(unsent) }
        return true
    }

    // MARK: - New task when configured provider is limited (or returned after reset + 1 min)

    /// Intercepts `startTask` when the user's configured provider has an active plan limit or just expired.
    func interceptNewTaskForPlanLimit(_ instruction: String, isInstantFallback: Bool) -> NewTaskLimitAction {
        let configuredModel = handoverConfiguredModelID() ?? settings().model
        guard let limitedProvider = LimitedProvider(modelID: configuredModel) else {
            if activeHandoverModelOverride != nil {
                clearActiveSubstitutionAndOverride(forceRestart: true)
            }
            return .continueNormalTask
        }

        // Check active limit (also clears limit if reset + 1 min passed OR predecessor account changed).
        let currentPrimaryMark = handoverPrimaryAccountMark(limitedProvider)
        guard let limitRecord = handoverStore.activeLimit(for: limitedProvider,
                                                          currentAccountMark: currentPrimaryMark) else {
            // Limit expired or predecessor account changed: return to the primary model on this new task,
            // always in a new conversation and through the normal start gate.
            if activeHandoverModelOverride != nil || activeSubstitution != nil {
                clearActiveSubstitutionAndOverride(forceRestart: true)
            }
            return .continueNormalTask
        }

        let policy = handoverPolicy(limitedProvider)
        let initialIdentity = policy.successor.flatMap { handoverSuccessorIdentity($0) }
        let decision = handoverStore.resolveDecision(
            for: limitedProvider,
            policy: policy,
            currentSuccessorIdentity: initialIdentity
        )

        switch decision {
        case .stopNoSuccessor, .stopSelfSuccessor:
            if activeHandoverModelOverride != nil || activeSubstitution != nil {
                clearActiveSubstitutionAndOverride(forceRestart: true)
            }
            return .continueNormalTask

        case .stopModeIsStop:
            if activeHandoverModelOverride != nil || activeSubstitution != nil {
                clearActiveSubstitutionAndOverride(forceRestart: true)
            }
            generation += 1
            unsentTaskInstruction = instruction
            taskConnection = settings().connection
            let reason = handoverLastPrimaryReasons[limitedProvider] ?? L10n.tr("agent.error.generic_model")
            endTaskWithError(reason)
            ui.agentInstructionNotSent(instruction)
            return .handled

        case let .stopSuccessorLimited(successor, _):
            if activeHandoverModelOverride != nil || activeSubstitution != nil {
                clearActiveSubstitutionAndOverride(forceRestart: true)
            }
            generation += 1
            unsentTaskInstruction = instruction
            taskConnection = settings().connection
            let primaryReason = handoverLastPrimaryReasons[limitedProvider] ?? L10n.tr("agent.error.generic_model")
            let secondaryReason = LimitedProvider(providerID: successor.providerID).flatMap { handoverLastPrimaryReasons[$0] }
                ?? L10n.tr("agent.error.generic_model")
            failWithBothReasons(primaryReason: primaryReason,
                                successorName: successor.providerName,
                                successorReason: secondaryReason,
                                limitedProvider: limitedProvider,
                                limitRecord: limitRecord)
            ui.agentInstructionNotSent(instruction)
            return .handled

        case let .proceedAutomatic(successor, viaConsent):
            // K4: Also check unknown critical outcomes left over from a failed instant command before sending to successor.
            if isInstantFallback, stopForUnknownCriticalOutcomeIfNeeded(successor: successor) {
                ui.agentInstructionNotSent(instruction)
                return .handled
            }

            // Under an active "until reset" consent, or when `.auto` already has this successor standing in (with verified
            // unchanged identity in both), run through normal `startTask` with the successor as `effectiveAgentModel` so the
            // successor's conversation continues under normal rules (stale/length/account checks) and passes
            // `modelMayStart(current)`.
            let alreadyStandsIn = activeSubstitution?.scope == .untilReset && activeSubstitution?.successor == successor
                && activeSubstitution?.limitedProvider == limitedProvider && activeHandoverModelOverride == successor.modelID
            if viaConsent || alreadyStandsIn,
               let identity = initialIdentity,
               identity.accountMark.isConfirmedForSending,
               !handoverIsConnectionBusyElsewhere(successor.providerID) {
                setHandoverModelOverride(successor.modelID)
                let substitution = HandoverSubstitution(
                    limitedProvider: limitedProvider,
                    resetsAt: limitRecord.resetsAt,
                    resetDateIsTrusted: limitRecord.resetDateIsTrusted,
                    successor: successor,
                    scope: .untilReset
                )
                setActiveSubstitution(substitution)
                let active = ActiveTaskHandover(
                    limitedProvider: limitedProvider,
                    limitRecord: limitRecord,
                    primaryReason: handoverLastPrimaryReasons[limitedProvider] ?? L10n.tr("agent.error.generic_model"),
                    successor: successor,
                    scope: .untilReset
                )
                return .continueNormalTaskOnSubstitute(active)
            }

            prepareNewTaskForHandover(instruction, resetStepLog: !isInstantFallback)
            beginHandoverDecisionAndReadiness(
                limitedProvider: limitedProvider,
                limitRecord: limitRecord,
                primaryReason: handoverLastPrimaryReasons[limitedProvider] ?? L10n.tr("agent.error.generic_model"),
                policy: policy,
                successor: successor,
                isMidTask: false,
                isAutomatic: true,
                viaUntilResetConsent: viaConsent,
                approvedChoice: (viaConsent || policy.mode == .auto) ? .untilReset : .thisTaskOnly,
                unsentInstruction: instruction
            )
            return .handled

        case let .askUser(successor):
            if isInstantFallback, stopForUnknownCriticalOutcomeIfNeeded(successor: successor) {
                ui.agentInstructionNotSent(instruction)
                return .handled
            }
            // Identity change or no until-reset consent -> clear any stale override and show the handover card.
            if activeHandoverModelOverride != nil || activeSubstitution != nil {
                clearActiveSubstitutionAndOverride(forceRestart: true)
            }
            prepareNewTaskForHandover(instruction, resetStepLog: !isInstantFallback)
            beginHandoverDecisionAndReadiness(
                limitedProvider: limitedProvider,
                limitRecord: limitRecord,
                primaryReason: handoverLastPrimaryReasons[limitedProvider] ?? L10n.tr("agent.error.generic_model"),
                policy: policy,
                successor: successor,
                isMidTask: false,
                isAutomatic: false,
                viaUntilResetConsent: false,
                approvedChoice: nil,
                unsentInstruction: instruction
            )
            return .handled
        }
    }

    private func prepareNewTaskForHandover(_ instruction: String, resetStepLog: Bool) {
        lastInstantScroll = nil
        runsInstantly = false
        generation += 1
        cancelLook()
        stepCount = 0
        formatRetries = 0
        resetProgressTracking()
        clearSteer()
        phaseBeforeConfirm = nil
        taskAwaitsCLI = false
        executor.isPaused = false
        if executor.isFrozen { executor.unfreeze() }
        if resetStepLog { executor.resetStepLog() }
        unsentTaskInstruction = instruction
        currentTaskInstructions = [instruction]
        handoverUnsentAdditions = []
        returnableInstruction = nil
        lastUnsent = nil
        taskConnection = settings().connection
        ui.agentTaskStarted(instruction)
    }

    // MARK: - Readiness check + Handover card

    private func beginHandoverDecisionAndReadiness(
        limitedProvider: LimitedProvider,
        limitRecord: PlanLimitRecord,
        primaryReason: String,
        policy: HandoverPolicy,
        successor: HandoverSuccessor,
        isMidTask: Bool,
        isAutomatic: Bool,
        viaUntilResetConsent: Bool,
        approvedChoice: HandoverChoice?,
        unsentInstruction: String?,
        existingBaseline: HandoverIdentity? = nil,
        approvedOnCard: Bool = false
    ) {
        let gen = generation
        guard let currentIdentity = handoverSuccessorIdentity(successor),
              !currentIdentity.accountMark.isUnknown else {
            let reason = HandoverMessages.connectionChangedMessage(successorName: successor.providerName)
            failBeforeHandoverCard(primaryReason: primaryReason, successorName: successor.providerName,
                                   reason: reason, isMidTask: isMidTask, unsentInstruction: unsentInstruction)
            return
        }
        let baselineIdentity: HandoverIdentity
        if let existingBaseline {
            let allowInitial = !existingBaseline.accountMark.isConfirmedForSending
            guard existingBaseline.matches(currentIdentity, allowInitialCodexRead: allowInitial)
                    || (!existingBaseline.accountMark.isConfirmedForSending
                        && existingBaseline.configurationMatches(currentIdentity)
                        && !currentIdentity.accountMark.isUnknown) else {
                let reason = HandoverMessages.connectionChangedMessage(successorName: successor.providerName)
                failBeforeHandoverCard(primaryReason: primaryReason, successorName: successor.providerName,
                                       reason: reason, isMidTask: isMidTask, unsentInstruction: unsentInstruction)
                return
            }
            baselineIdentity = existingBaseline
        } else {
            baselineIdentity = currentIdentity
        }
        guard !handoverIsConnectionBusyElsewhere(successor.providerID) else {
            let reason = HandoverMessages.connectionChangedMessage(successorName: successor.providerName)
            failBeforeHandoverCard(primaryReason: primaryReason, successorName: successor.providerName,
                                   reason: reason, isMidTask: isMidTask, unsentInstruction: unsentInstruction)
            return
        }

        let pending = PendingHandover(
            generation: gen,
            limitedProvider: limitedProvider,
            limitRecord: limitRecord,
            primaryReason: primaryReason,
            policy: policy,
            successor: successor,
            baselineIdentity: baselineIdentity,
            approvedChoice: approvedChoice,
            approvedOnCard: approvedOnCard,
            isMidTask: isMidTask,
            isAutomatic: isAutomatic,
            viaUntilResetConsent: viaUntilResetConsent,
            unsentInstruction: unsentInstruction
        )
        handoverState = .awaitingDecision(pending)

        // Start readiness check (max 20 s) immediately alongside the card.
        let readinessTask = startReadinessTask(for: successor, baseline: baselineIdentity, generation: gen)
        updatePendingHandover(generation: gen) { $0.readinessTask = readinessTask }

        if isAutomatic {
            phase = .starting
            let chosen = approvedChoice ?? (viaUntilResetConsent ? .untilReset : .thisTaskOnly)
            handoverFlowTask?.cancel()
            handoverFlowTask = Task { [weak self] in
                guard let self else { return }
                let readiness = await readinessTask.value
                guard gen == self.generation, case let .awaitingDecision(currentPending) = self.handoverState else {
                    return
                }
                self.completeAfterDecision(
                    pending: currentPending,
                    choice: chosen,
                    readiness: readiness
                )
            }
            return
        }

        // Interactive card: phase `.confirming` so mouse movement toward the button does not trigger pause.
        phase = .confirming
        let mayIncludeScreenshot = successorScreenshotAllowed(for: successor)
        let offer = HandoverOffer(
            limitedProvider: limitedProvider,
            resetsAt: limitRecord.resetsAt,
            resetDateIsTrusted: limitRecord.resetDateIsTrusted,
            successor: successor,
            payload: HandoverPayloadSummary(
                includesInstructions: true,
                includesStepLog: isMidTask && !executor.stepLog.formattedForSuccessor().isEmpty,
                includesFreshScreen: true,
                mayIncludeScreenshot: mayIncludeScreenshot
            ),
            isMidTask: isMidTask,
            readiness: .checking,
            timeoutSeconds: Self.durationSeconds(handoverCardTimeout)
        )

        handoverFlowTask?.cancel()
        handoverFlowTask = Task { [weak self] in
            guard let self else { return }
            let (choice, declineReason) = await self.awaitHandoverCardChoice(offer: offer, generation: gen)
            guard gen == self.generation, case let .awaitingDecision(currentPending) = self.handoverState else {
                return
            }
            guard choice != .stop else {
                self.handleHandoverDeclined(currentPending, reason: declineReason ?? .user)
                return
            }
            self.updatePendingHandover(generation: gen) {
                $0.approvedChoice = choice
                $0.approvedOnCard = true
            }
            // Leave `.confirming` once the user has clicked approve so the UI reflects readiness progress
            // and grabbing the mouse while readiness finishes can pause cleanly.
            self.phase = .starting
            // Wait for readiness check if still running after the user clicked approve.
            let readiness = await readinessTask.value
            guard gen == self.generation, case let .awaitingDecision(latestPending) = self.handoverState else {
                return
            }
            self.completeAfterDecision(pending: latestPending, choice: choice, readiness: readiness)
        }
    }

    /// Runs `handoverCheckReadiness` raced against `handoverReadinessTimeout` (20 s) without waiting for a
    /// non-cancellable readiness check to finish after timeout.
    private func startReadinessTask(for successor: HandoverSuccessor, baseline: HandoverIdentity,
                                    generation gen: Int) -> Task<HandoverReadinessState, Never> {
        let timeout = handoverReadinessTimeout
        let sleep = sleepForHandover
        let timeoutMessage = HandoverMessages.readinessTimeoutMessage(successorName: successor.providerName)
        return Task { @MainActor [weak self] in
            guard let self else { return .failed(timeoutMessage) }
            let race = ReadinessRace()
            let outcome: HandoverReadinessState = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    race.setContinuation(continuation)
                    let checkTask = Task { @MainActor [weak self] in
                        guard let self else {
                            race.resolve(.failed(timeoutMessage))
                            return
                        }
                        let result: HandoverReadinessState
                        do {
                            if let problem = try await self.handoverCheckReadiness(successor) {
                                result = .failed(problem)
                            } else {
                                result = .ready
                            }
                        } catch {
                            if Task.isCancelled || error is CancellationError {
                                result = .failed(timeoutMessage)
                            } else {
                                result = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                            }
                        }
                        race.resolve(result)
                    }
                    let timeoutTask = Task { @MainActor in
                        do {
                            try await sleep(timeout)
                            race.resolve(.failed(timeoutMessage))
                        } catch {
                            return
                        }
                    }
                    race.setTasks(checkTask: checkTask, timeoutTask: timeoutTask)
                }
            } onCancel: {
                Task { @MainActor in
                    race.cancel(with: .failed(timeoutMessage))
                }
            }

            guard !Task.isCancelled, gen == self.generation else { return outcome }

            // First identity verification immediately after readiness check (`allowInitialCodexRead: true`).
            let verifiedOutcome: HandoverReadinessState
            if case .ready = outcome {
                if let afterCheck = self.handoverSuccessorIdentity(successor),
                   baseline.matches(afterCheck, allowInitialCodexRead: true),
                   !self.handoverIsConnectionBusyElsewhere(successor.providerID) {
                    self.updatePendingHandover(generation: gen) { $0.confirmedIdentity = afterCheck }
                    verifiedOutcome = .ready
                } else {
                    verifiedOutcome = .failed(HandoverMessages.connectionChangedMessage(successorName: successor.providerName))
                }
            } else {
                verifiedOutcome = outcome
            }

            self.updatePendingHandover(generation: gen) { $0.readinessState = verifiedOutcome }
            self.ui.agentHandoverReadinessChanged(verifiedOutcome)
            if case let .failed(reason) = verifiedOutcome {
                self.ui.agentHandoverStatus(.readinessFailed(reason))
            }
            return verifiedOutcome
        }
    }

    @MainActor
    private final class ReadinessRace {
        private var continuation: CheckedContinuation<HandoverReadinessState, Never>?
        private var checkTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?
        private var finished = false
        private var earlyOutcome: HandoverReadinessState?

        func setContinuation(_ continuation: CheckedContinuation<HandoverReadinessState, Never>) {
            if let earlyOutcome {
                self.earlyOutcome = nil
                finished = true
                continuation.resume(returning: earlyOutcome)
                return
            }
            self.continuation = continuation
        }

        func setTasks(checkTask: Task<Void, Never>, timeoutTask: Task<Void, Never>) {
            if finished {
                checkTask.cancel()
                timeoutTask.cancel()
                return
            }
            self.checkTask = checkTask
            self.timeoutTask = timeoutTask
        }

        func resolve(_ outcome: HandoverReadinessState) {
            guard !finished else { return }
            finished = true
            checkTask?.cancel()
            timeoutTask?.cancel()
            checkTask = nil
            timeoutTask = nil
            if let continuation {
                self.continuation = nil
                continuation.resume(returning: outcome)
            } else {
                earlyOutcome = outcome
            }
        }

        func cancel(with outcome: HandoverReadinessState) {
            resolve(outcome)
        }
    }

    private func awaitHandoverCardChoice(offer: HandoverOffer,
                                         generation gen: Int) async -> (HandoverChoice, HandoverDeclineReason?) {
        let timeout = handoverCardTimeout
        let sleep = sleepForHandover

        return await withCheckedContinuation { continuation in
            guard gen == self.generation, case .awaitingDecision = self.handoverState else {
                continuation.resume(returning: (.stop, .user))
                return
            }
            self.updatePendingHandover(generation: gen) { $0.cardContinuation = continuation }

            let cardTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let choice = await self.ui.agentAskHandover(offer)
                self.resolveHandoverCard(choice, generation: gen, reason: choice == .stop ? .user : nil)
            }
            let timeoutTask = Task { @MainActor [weak self] in
                do { try await sleep(timeout) } catch { return }
                self?.resolveHandoverCard(.stop, generation: gen, reason: .noAnswer)
            }
            self.updatePendingHandover(generation: gen) {
                $0.cardTask = cardTask
                $0.cardTimeoutTask = timeoutTask
            }
        }
    }

    func resolveHandoverCard(_ choice: HandoverChoice, generation gen: Int, reason: HandoverDeclineReason? = nil) {
        guard gen == generation, case var .awaitingDecision(pending) = handoverState else { return }
        guard let continuation = pending.cardContinuation else { return }
        pending.cardContinuation = nil
        pending.cardTimeoutTask?.cancel()
        pending.cardTimeoutTask = nil
        if choice == .stop {
            pending.cardTask?.cancel()
            pending.cardTask = nil
        }
        handoverState = .awaitingDecision(pending)
        continuation.resume(returning: (choice, reason))
    }

    func handleHandoverDeclined(_ pending: PendingHandover, reason: HandoverDeclineReason) {
        ui.agentHandoverStatus(.declined(successor: pending.successor, reason: reason))
        // `stop()` itself returns `pending.unsentInstruction` / `handoverUnsentAdditions` via `agentInstructionNotSent`.
        stop(emitDeclinedForOpenCard: false)
    }

    private func completeAfterDecision(pending: PendingHandover, choice: HandoverChoice,
                                       readiness: HandoverReadinessState) {
        guard pending.generation == generation else { return }
        switch readiness {
        case .ready:
            guard let confirmedIdentity = pending.confirmedIdentity else {
                let reason = HandoverMessages.connectionChangedMessage(successorName: pending.successor.providerName)
                failHandoverBeforeSend(pending, reason: reason)
                return
            }
            executeHandoverSwitch(pending: pending, choice: choice, confirmedIdentity: confirmedIdentity)
        case let .failed(reason):
            failHandoverBeforeSend(pending, reason: reason)
        case .checking:
            let reason = HandoverMessages.readinessTimeoutMessage(successorName: pending.successor.providerName)
            failHandoverBeforeSend(pending, reason: reason)
        }
    }

    // MARK: - Executing the switch & sending the first message

    private func executeHandoverSwitch(pending: PendingHandover, choice: HandoverChoice,
                                       confirmedIdentity: HandoverIdentity) {
        let gen = pending.generation
        guard gen == generation else { return }

        var switchingPending = pending
        switchingPending.approvedChoice = choice
        switchingPending.confirmedIdentity = confirmedIdentity
        // Transition to `.switching`: predecessor is released, successor remains in use.
        handoverState = .switching(switchingPending)

        // Clear all predecessor screen/parser/progress/feedback state without calling `executor.taskEnded()`,
        // so `stepLog` and `stepCount` stay intact for the successor.
        screenLists.reset()
        nextScreenInFull = false
        dropSayPreview()
        parser.reset()
        turn = TurnState()
        batchFailure = nil
        drainedFailure = nil
        lastFailure = nil
        consecutiveFailedTurns = 0
        lastScreenFingerprint = nil
        lastBatch = []
        pendingBatch = []
        repeatStreak = 0
        doneRefusals = 0
        screenForGate = nil
        _ = executor.takeFeedback()
        executor.modelHandedOver()

        // Switch single source of truth to the successor (in memory only; never mutates `settings.model`).
        // Do NOT launch or warm up the successor session until the fresh screen is read and the final
        // synchronous identity & start-gate checks pass right before `session.send`.
        setHandoverModelOverride(pending.successor.modelID)
        let successorSettings = settings()

        phase = .thinking
        let clock = ContinuousClock()
        let started = clock.now

        // Observe a FRESH screen AFTER switching to the successor, under the successor's screenshot policy.
        lookTask = Task { [weak self] in
            guard let self else { return }
            var rulesVersion = self.screenshotRulesVersion()
            guard var observation = await self.observeOnce(successorSettings, modelAsked: false, generation: gen) else { return }
            if self.screenshotRulesVersion() != rulesVersion { // Once more, as in `observeAndSend`.
                rulesVersion = self.screenshotRulesVersion()
                guard let again = await self.observeOnce(successorSettings, modelAsked: false, generation: gen) else { return }
                observation = again
                if self.screenshotRulesVersion() != rulesVersion { observation.screenshotJPEG = nil }
            }
            guard gen == self.generation, case let .switching(currentPending) = self.handoverState else {
                return
            }
            if successorSettings.screenshotPolicy != .never,
               self.ownTaskAllowsScreenshots(observation),
               !observation.screenRecordingAvailable,
               successorSettings.screenshotPolicy == .always {
                self.revertOverrideIfNeeded(for: currentPending)
                self.handoverState = .idle
                self.stopForMissingPermission(.screenRecording)
                return
            }

            let perceptionMs = Self.milliseconds(started.duration(to: clock.now))
            self.finalizeAndSendToSuccessor(
                pending: currentPending,
                choice: choice,
                confirmedIdentity: confirmedIdentity,
                observation: observation,
                perceptionMs: perceptionMs
            )
        }
    }

    /// Synchronous final check + start gate + session restart + send:
    /// ZERO `await` between identity verification and `session.send`.
    private func finalizeAndSendToSuccessor(
        pending: PendingHandover,
        choice: HandoverChoice,
        confirmedIdentity: HandoverIdentity,
        observation: ScreenObservation,
        perceptionMs: Int
    ) {
        // Second identity check right before switching session & sending (`allowInitialCodexRead: false`: strict match).
        guard let finalIdentity = handoverSuccessorIdentity(pending.successor),
              confirmedIdentity.matches(finalIdentity, allowInitialCodexRead: false),
              !handoverIsConnectionBusyElsewhere(pending.successor.providerID) else {
            let reason = HandoverMessages.connectionChangedMessage(successorName: pending.successor.providerName)
            failHandoverBeforeSend(pending, reason: reason)
            return
        }

        // Check `modelMayStart` for the successor right before `session.restart` (Audit Blocker 3).
        let successorSettings = settings()
        guard modelMayStart(successorSettings), !handoverIsModelSelectionInProgress() else {
            if !pending.isMidTask,
               let unsent = unsentTaskInstruction ?? pending.unsentInstruction ?? collectUnsentHandoverInstruction() {
                abortHandoverTransition(keepUntilResetOverride: pending.viaUntilResetConsent)
                refuseModelRequest(unsent)
            } else {
                let reason = HandoverMessages.notReadyToStartMessage(successorName: pending.successor.providerName)
                failHandoverBeforeSend(pending, reason: reason)
            }
            return
        }

        // Always start a brand-new conversation on the successor (also when sharing HTTPModelSession).
        do {
            try session.restart(config: nil)
        } catch {
            failHandoverBeforeSend(pending, reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return
        }
        resetConversation()
        launchSettings = successorSettings
        taskConnection = successorSettings.connection
        needsRestart = false
        shown = nil
        lastUnsent = nil

        guard !session.accountMayHaveChanged else {
            let reason = HandoverMessages.connectionChangedMessage(successorName: pending.successor.providerName)
            failHandoverBeforeSend(pending, reason: reason)
            return
        }

        // Build first message with `feedback: []` so predecessor feedback can never leak.
        let freshScreen = screenText(observation, feedback: [], forceFull: true)
        let firstMessage: String
        if pending.isMidTask {
            let parts = HandoverPromptBuilder.buildFirstMessage(
                instructions: currentTaskInstructions,
                stepLog: executor.stepLog,
                freshScreen: freshScreen
            )
            firstMessage = parts.message
        } else {
            let instruction = currentTaskInstructions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let effectiveInstruction = instruction.isEmpty ? (unsentTaskInstruction ?? "") : instruction
            firstMessage = HandoverPromptBuilder.buildNewTaskForSuccessor(
                instruction: effectiveInstruction,
                freshScreen: freshScreen
            )
        }

        // Unfreeze executor right before sending; if send fails, `failHandoverBeforeSend` ends cleanly.
        if executor.isFrozen { executor.unfreeze() }

        do {
            try session.send(text: firstMessage, imageJPEG: observation.screenshotJPEG, priority: nil)
        } catch ClaudeSessionError.accountChanged {
            let reason = HandoverMessages.connectionChangedMessage(successorName: pending.successor.providerName)
            failHandoverBeforeSend(pending, reason: reason)
            return
        } catch {
            screenLists.reset()
            failHandoverBeforeSend(pending, reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return
        }

        // Send succeeded: commit consent / substitution / runningSuccessor state and clear unsent additions.
        handoverUnsentAdditions = []
        let scope: HandoverSubstitution.Scope
        if pending.policy.mode == .auto && pending.isAutomatic && !pending.viaUntilResetConsent && !pending.approvedOnCard {
            // In `.auto`, show "standing in until <reset>" without creating an explicit `.untilReset` consent.
            scope = .untilReset
        } else if choice == .untilReset || pending.viaUntilResetConsent {
            handoverStore.grantUntilReset(for: pending.limitedProvider, successor: pending.successor,
                                          identity: finalIdentity)
            scope = .untilReset
        } else {
            scope = .currentTaskOnly
        }
        if pending.policy.mode == .auto {
            if pending.approvedOnCard {
                if choice == .untilReset {
                    handoverStore.acceptIdentityUntilReset(for: pending.limitedProvider, identity: finalIdentity)
                }
            } else if handoverPolicy(pending.limitedProvider).successor == pending.successor {
                // Another model chosen in Settings meanwhile has its own baseline: this one would make the next task ask.
                handoverStore.recordAutoBaseline(for: pending.limitedProvider, identity: finalIdentity)
            }
        }

        let substitution = HandoverSubstitution(
            limitedProvider: pending.limitedProvider,
            resetsAt: pending.limitRecord.resetsAt,
            resetDateIsTrusted: pending.limitRecord.resetDateIsTrusted,
            successor: pending.successor,
            scope: scope
        )
        setActiveSubstitution(substitution)
        handoverState = .runningSuccessor(ActiveTaskHandover(
            limitedProvider: pending.limitedProvider,
            limitRecord: pending.limitRecord,
            primaryReason: pending.primaryReason,
            successor: pending.successor,
            scope: scope
        ))

        ui.agentHandoverStatus(.takingOver(successor: pending.successor))

        var gateScreen = observation
        gateScreen.screenshotJPEG = nil
        screenForGate = gateScreen
        lastScreenFingerprint = ScreenFingerprint.of(observation)
        returnableInstruction = pending.isMidTask ? nil : unsentTaskInstruction
        unsentTaskInstruction = nil
        shown = (launchSettings?.connection, false)
        parser.reset()
        turn = TurnState(sentAt: ContinuousClock.now, perceptionMs: perceptionMs, settleMs: nil)
        perf.sent(model: successorSettings.model, effort: effectiveEffort() ?? successorSettings.effort,
                  perceptionMs: perceptionMs)
        batchFailure = nil
        outstandingTurns += 1
        conversationTurns += 1
        lastActivity = now()
        setWorkingPhase(.thinking)
    }

    // MARK: - Pause / Resume during handover transitions

    /// Saves handover transition state on `userTookOver()` so `userResumed()` continues instead of silently finishing.
    /// Returns `(handled: Bool, preserveInFlightTurn: Bool)`.
    func pauseHandoverIfNeeded() -> (handled: Bool, preserveInFlightTurn: Bool) {
        switch handoverState {
        case .idle, .runningSuccessor:
            return (false, false)

        case var .freezing(ctx):
            handoverFreezeTask?.cancel()
            handoverFreezeTask = nil
            ctx.freezeCompleted = true
            pausedHandover = .freezing(ctx)
            handoverState = .idle
            // Keep Codex's in-flight `.result` from being dropped if we're still waiting for its reset date.
            return (true, ctx.receivedResult == nil)

        case let .awaitingDecision(pending):
            // Open interactive card has phase `.confirming` and is ignored by `userTookOver()`.
            // Cardless awaitingDecision (automatic handover, or approved card waiting on readiness):
            pending.readinessTask?.cancel()
            pending.cardTimeoutTask?.cancel()
            pending.cardTask?.cancel()
            handoverFlowTask?.cancel()
            handoverFlowTask = nil
            let resume = SavedHandoverResume(
                limitedProvider: pending.limitedProvider,
                limitRecord: pending.limitRecord,
                primaryReason: pending.primaryReason,
                policy: pending.policy,
                successor: pending.successor,
                baselineIdentity: pending.baselineIdentity,
                confirmedIdentity: pending.confirmedIdentity,
                approvedChoice: pending.approvedChoice ?? (pending.viaUntilResetConsent ? .untilReset : .thisTaskOnly),
                approvedOnCard: pending.approvedOnCard,
                isMidTask: pending.isMidTask,
                viaUntilResetConsent: pending.viaUntilResetConsent,
                unsentInstruction: unsentTaskInstruction ?? pending.unsentInstruction
            )
            pausedHandover = .resumeHandover(resume)
            handoverState = .idle
            return (true, false)

        case let .switching(pending):
            handoverFlowTask?.cancel()
            handoverFlowTask = nil
            let resume = SavedHandoverResume(
                limitedProvider: pending.limitedProvider,
                limitRecord: pending.limitRecord,
                primaryReason: pending.primaryReason,
                policy: pending.policy,
                successor: pending.successor,
                baselineIdentity: pending.baselineIdentity,
                confirmedIdentity: pending.confirmedIdentity,
                approvedChoice: pending.approvedChoice ?? (pending.viaUntilResetConsent ? .untilReset : .thisTaskOnly),
                approvedOnCard: pending.approvedOnCard,
                isMidTask: pending.isMidTask,
                viaUntilResetConsent: pending.viaUntilResetConsent,
                unsentInstruction: unsentTaskInstruction ?? pending.unsentInstruction
            )
            pausedHandover = .resumeHandover(resume)
            handoverState = .idle
            return (true, false)
        }
    }

    /// Resumes a handover transition paused by `userTookOver()`. Returns `true` if handled.
    func resumePausedHandoverIfNeeded() -> Bool {
        guard let paused = pausedHandover else { return false }
        pausedHandover = nil
        switch paused {
        case var .freezing(ctx):
            ctx.generation = generation
            ctx.freezeCompleted = true
            handoverState = .freezing(ctx)
            if ctx.receivedResult != nil {
                continueHandoverAfterFreezeAndResult(ctx)
            } else {
                phase = .thinking
            }
            return true

        case let .resumeHandover(saved):
            let currentUnsent = unsentTaskInstruction ?? saved.unsentInstruction
            if saved.viaUntilResetConsent {
                let currentPolicy = handoverPolicy(saved.limitedProvider)
                let currentIdentity = handoverSuccessorIdentity(saved.successor)
                guard handoverStore.validUntilResetConsent(for: saved.limitedProvider, policy: currentPolicy,
                                                           currentIdentity: currentIdentity) != nil else {
                    let reason = HandoverMessages.connectionChangedMessage(successorName: saved.successor.providerName)
                    failBeforeHandoverCard(primaryReason: saved.primaryReason,
                                           successorName: saved.successor.providerName,
                                           reason: reason,
                                           isMidTask: saved.isMidTask,
                                           unsentInstruction: currentUnsent)
                    return true
                }
            }
            beginHandoverDecisionAndReadiness(
                limitedProvider: saved.limitedProvider,
                limitRecord: saved.limitRecord,
                primaryReason: saved.primaryReason,
                policy: saved.policy,
                successor: saved.successor,
                isMidTask: saved.isMidTask,
                isAutomatic: true,
                viaUntilResetConsent: saved.viaUntilResetConsent,
                approvedChoice: saved.approvedChoice,
                unsentInstruction: currentUnsent,
                existingBaseline: saved.confirmedIdentity ?? saved.baselineIdentity,
                approvedOnCard: saved.approvedOnCard
            )
            return true
        }
    }

    // MARK: - Voice / input while handover is waiting, and cleanup hooks

    /// Handles `submit` while a handover is paused or in `.freezing`, `.awaitingDecision`, or `.switching`.
    /// Returns `true` when consumed.
    func handleSubmitDuringHandover(_ text: String, source: InputSource) -> Bool {
        if pausedHandover != nil {
            if HandoverVoiceCommand.classify(text) == .stop {
                stop()
                return true
            }
            appendWordsDuringHandoverTransition(text)
            return true
        }

        switch handoverState {
        case .idle, .runningSuccessor:
            return false

        case let .awaitingDecision(pending):
            if HandoverVoiceCommand.classify(text) == .stop {
                if !pending.isAutomatic, pending.cardContinuation != nil {
                    resolveHandoverCard(.stop, generation: pending.generation, reason: .user)
                } else {
                    // Blocker 1: voice "stop"/"nie"/"anuluj" after clicking approve while readiness runs!
                    handleHandoverDeclined(pending, reason: .user)
                }
                return true
            }
            if !pending.isAutomatic, pending.cardContinuation != nil {
                // Card is open: voice/text can never steer or approve; show `.chooseOnCard`.
                ui.agentHandoverStatus(.chooseOnCard)
                return true
            }
            // No card open (readiness running after approval, or automatic handover): treat as appended words.
            appendWordsDuringHandoverTransition(text)
            return true

        case .freezing, .switching:
            if HandoverVoiceCommand.classify(text) == .stop {
                stop()
                return true
            }
            // No card is open in `.freezing` or `.switching`: append to task instructions (sent after consent,
            // or returned via `agentInstructionNotSent` if the task ends before sending).
            appendWordsDuringHandoverTransition(text)
            return true
        }
    }

    func appendWordsDuringHandoverTransition(_ text: String) {
        currentTaskInstructions.append(text)
        handoverUnsentAdditions.append(text)
        if let existing = unsentTaskInstruction {
            unsentTaskInstruction = "\(existing)\n\(text)"
        }
    }

    /// Collects any words from a new-task handover or words appended during `.freezing`/`.switching`/pause
    /// that never reached any model, so callers can return them via `agentInstructionNotSent`.
    func collectUnsentHandoverInstruction() -> String? {
        if case let .awaitingDecision(pending) = handoverState, !pending.isMidTask {
            if let unsent = unsentTaskInstruction ?? pending.unsentInstruction, !unsent.isEmpty {
                handoverUnsentAdditions = []
                return unsent
            }
        }
        if case let .switching(pending) = handoverState, !pending.isMidTask {
            if let unsent = unsentTaskInstruction ?? pending.unsentInstruction, !unsent.isEmpty {
                handoverUnsentAdditions = []
                return unsent
            }
        }
        if case let .resumeHandover(saved) = pausedHandover, !saved.isMidTask {
            let additions = takeUnsentHandoverAdditions()
            if let unsent = unsentTaskInstruction, !unsent.isEmpty {
                return unsent
            }
            if let savedUnsent = saved.unsentInstruction, !savedUnsent.isEmpty {
                return additions.map { "\(savedUnsent)\n\($0)" } ?? savedUnsent
            }
            return additions
        }
        return takeUnsentHandoverAdditions()
    }

    func takeUnsentHandoverAdditions() -> String? {
        guard !handoverUnsentAdditions.isEmpty else { return nil }
        let joined = handoverUnsentAdditions.joined(separator: "\n")
        handoverUnsentAdditions = []
        return joined
    }

    /// Verifies the permission ("Use … until" on the card, or `.auto`), identity and busy state right before sending a normal
    /// `startTask` running on a substitute. Returns `false` (and aborts/reverts) if anything changed before sending.
    func verifySubstituteBeforeNormalTaskSend() -> Bool {
        guard case let .runningSuccessor(active) = handoverState else { return true }
        let policy = handoverPolicy(active.limitedProvider)
        let currentIdentity = handoverSuccessorIdentity(active.successor)
        let decision = handoverStore.resolveDecision(for: active.limitedProvider, policy: policy, currentSuccessorIdentity: currentIdentity)
        guard case let .proceedAutomatic(successor, _) = decision, successor == active.successor,
              currentIdentity?.accountMark.isConfirmedForSending == true,
              !handoverIsConnectionBusyElsewhere(active.successor.providerID) else {
            let unsent = unsentTaskInstruction
            clearActiveSubstitutionAndOverride(forceRestart: true)
            endTaskAfterConnectionChange(
                HandoverMessages.connectionChangedMessage(successorName: active.successor.providerName),
                refused: unsent
            )
            return false
        }
        return true
    }

    /// Aborts any in-flight handover transition (called from `stop()`, `endTaskWithError()`,
    /// `endTaskAfterConnectionChange()`, `sessionTerminated()`).
    func abortHandoverTransition(keepUntilResetOverride: Bool) {
        handoverFreezeTask?.cancel()
        handoverFreezeTask = nil
        handoverFlowTask?.cancel()
        handoverFlowTask = nil
        pausedHandover = nil
        handoverUnsentAdditions = []
        if executor.isFrozen { executor.unfreeze() }

        switch handoverState {
        case .idle:
            break
        case .freezing:
            handoverState = .idle
        case var .awaitingDecision(pending):
            pending.readinessTask?.cancel()
            pending.cardTimeoutTask?.cancel()
            pending.cardTask?.cancel()
            let continuation = pending.cardContinuation
            pending.cardContinuation = nil
            handoverState = .idle
            continuation?.resume(returning: (.stop, .user))
        case .switching:
            handoverState = .idle
            // Shut down the newly switched session if we aborted before sending anything.
            session.shutdown()
            launchSettings = nil
            resetConversation()
        case .runningSuccessor:
            handoverState = .idle
        }

        reconcileSubstitutionWhenIdle(keepUntilResetOverride: keepUntilResetOverride)
    }

    /// Called when a task finishes cleanly (`finishTask`), errors, or stops: keeps the temporary override
    /// only when an active "until reset" substitution still applies; otherwise reverts to the configured model.
    func reconcileSubstitutionWhenIdle(keepUntilResetOverride: Bool) {
        if keepUntilResetOverride,
           let configuredModel = handoverConfiguredModelID() ?? launchSettings?.model,
           let limited = LimitedProvider(modelID: configuredModel) {
            let policy = handoverPolicy(limited)
            if let sub = handoverStore.activeUntilResetSubstitution(for: limited, policy: policy) {
                let currentIdentity = handoverSuccessorIdentity(sub.successor)
                let hasConsent = handoverStore.validUntilResetConsent(for: limited, policy: policy,
                                                                      currentIdentity: currentIdentity) != nil
                let hasValidAuto = policy.mode == .auto && !policy.autoDemotedToAsk
                    && (currentIdentity.map { !$0.accountMark.isUnknown } ?? true)
                if hasConsent || hasValidAuto {
                    setHandoverModelOverride(sub.successor.modelID)
                    setActiveSubstitution(sub)
                    return
                }
            }
        }
        // Revert override for `.thisTaskOnly` or expired/invalidated substitution.
        if activeHandoverModelOverride != nil {
            setHandoverModelOverride(nil)
            needsRestart = true
        }
        setActiveSubstitution(nil)
    }

    private func clearActiveSubstitutionAndOverride(forceRestart: Bool) {
        if activeHandoverModelOverride != nil {
            setHandoverModelOverride(nil)
            if forceRestart {
                needsRestart = true
                shown?.isForeign = true
            }
        }
        setActiveSubstitution(nil)
    }

    func setHandoverModelOverride(_ modelID: String?) {
        guard activeHandoverModelOverride != modelID else { return }
        activeHandoverModelOverride = modelID
        onHandoverModelOverrideChanged(modelID)
    }

    func setActiveSubstitution(_ substitution: HandoverSubstitution?) {
        guard activeSubstitution != substitution else { return }
        activeSubstitution = substitution
        ui.agentHandoverSubstitutionChanged(substitution)
    }

    private func revertOverrideIfNeeded(for pending: PendingHandover) {
        reconcileSubstitutionWhenIdle(keepUntilResetOverride: pending.viaUntilResetConsent)
    }

    private func failBeforeHandoverCard(primaryReason: String, successorName: String, reason: String,
                                        isMidTask: Bool, unsentInstruction: String?) {
        let additions = takeUnsentHandoverAdditions()
        let unsentForNewTask = unsentTaskInstruction ?? unsentInstruction ?? additions
        handoverState = .idle
        if isMidTask {
            failWithBothReasons(primaryReason: primaryReason, successorName: successorName, successorReason: reason,
                                limitedProvider: nil, limitRecord: nil)
            if let additions { ui.agentInstructionNotSent(additions) }
        } else {
            ui.agentHandoverStatus(.readinessFailed(reason))
            endTaskWithError(reason)
            if let unsentForNewTask { ui.agentInstructionNotSent(unsentForNewTask) }
        }
    }

    private func failHandoverBeforeSend(_ pending: PendingHandover, reason: String) {
        let unsent = pending.isMidTask ? takeUnsentHandoverAdditions() : (unsentTaskInstruction ?? pending.unsentInstruction)
        // Shutdown any freshly switched session so nothing lingers.
        if case .switching = handoverState {
            session.shutdown()
            launchSettings = nil
            resetConversation()
        }
        abortHandoverTransition(keepUntilResetOverride: pending.viaUntilResetConsent)
        if pending.isMidTask {
            failWithBothReasons(primaryReason: pending.primaryReason,
                                successorName: pending.successor.providerName,
                                successorReason: reason,
                                limitedProvider: pending.limitedProvider,
                                limitRecord: pending.limitRecord)
            if let unsent { ui.agentInstructionNotSent(unsent) }
        } else {
            ui.agentHandoverStatus(.readinessFailed(reason))
            endTaskWithError(reason)
            if let unsent { ui.agentInstructionNotSent(unsent) }
        }
    }

    private func failWithBothReasons(primaryReason: String, successorName: String, successorReason: String,
                                     limitedProvider: LimitedProvider? = nil, limitRecord: PlanLimitRecord? = nil) {
        ui.agentHandoverStatus(.bothFailed(
            primaryReason: primaryReason,
            successorReason: successorReason,
            limitedProvider: limitedProvider,
            resetsAt: limitRecord?.resetsAt,
            resetDateIsTrusted: limitRecord?.resetDateIsTrusted ?? false
        ))
        let message = HandoverMessages.bothFailedMessage(
            primaryReason: primaryReason,
            successorName: successorName,
            successorReason: successorReason
        )
        endTaskWithError(message)
    }

    private func updatePendingHandover(generation gen: Int, _ mutate: (inout PendingHandover) -> Void) {
        guard gen == generation, case var .awaitingDecision(pending) = handoverState else { return }
        mutate(&pending)
        handoverState = .awaitingDecision(pending)
    }

    private func successorScreenshotAllowed(for successor: HandoverSuccessor) -> Bool {
        if let override = handoverSuccessorAllowsScreenshots {
            return override(successor)
        }
        return settings().screenshotPolicy != .never
    }

    private static func durationSeconds(_ duration: Duration) -> TimeInterval {
        let c = duration.components
        return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) / 1e18
    }
}
