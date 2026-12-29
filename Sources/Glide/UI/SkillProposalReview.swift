import Foundation
import GlideCore

/// The question at the end of a review: save or remove exactly what the review showed.
struct SkillProposalQuestion: Equatable {
    let id = UUID()
    let shownAt: TimeInterval
    var isAttemptRefused = false
}

/// Deciding about what an agent proposed. The user opens a proposal, reads it for as long as they want, and only then gets a
/// question that waits 60 s. Nothing here starts a skill.
extension SkillLibrary {
    /// Reads the version the proposal is about again and opens the review. Nothing changes on disk.
    func openProposal(_ id: UUID) async {
        guard !isBusy, let proposal = proposals.first(where: { $0.id == id }) else { return }
        clearMessages()
        let opened = window
        isSaving = true
        defer { isSaving = false }
        do {
            let base = try await store.base(of: proposal)
            // Closed, cancelled or taken back meanwhile.
            guard window === opened, store.inbox.isAllowed(id) else { return }
            draft = try SkillDraftState(reviewing: proposal, base: base)
            isSaving = false
            advanceDraftToReview()
            store.inbox.beginReview(id)
        } catch {
            await reload()
            switch error as? SkillLibraryError {
            case .changedUnderneath, .notFound:
                endOutdated(proposal)
            case .nameConflict:
                // An unapproved folder in the way is the user's own business: they can remove it, and the proposal waits.
                if items.contains(where: { $0.name == proposal.name && $0.isVerified }) { store.inbox.finish(id, .failed(.exists)) }
                report(error)
            default:
                report(error)
            }
        }
    }

    /// The end of the review. Asks, and changes nothing yet.
    func askAboutProposal() {
        guard !isSaving, let current = draft, let proposal = current.proposal, current.question == nil, current.hasReviewedExactBytes(),
              current.confirmsAssignments || !current.needsAssignmentConfirmation else { return }
        guard store.inbox.isAllowed(proposal.id) else { return store.inbox.finish(proposal.id, .interrupted) }
        let question = SkillProposalQuestion(shownAt: uptime())
        draft?.errorMessage = nil
        draft?.question = question
        questionTimeout = Task { [weak self] in
            await self?.sleep(.seconds(CommandPanelController.confirmTimeout))
            guard !Task.isCancelled, let self, self.draft?.question?.id == question.id, !self.isSaving else { return }
            self.expireQuestion()
        }
        announce(SkillProposalText.question(of: current))
    }

    /// Back to the review. Decides nothing.
    func leaveQuestion() {
        guard !isSaving else { return }
        draft?.question = nil
    }

    private func expireQuestion() {
        let message = L10n.tr("skills.proposal.expired")
        draft?.question = nil
        draft?.errorMessage = message
        announce(message)
    }

    /// Works at once.
    func declineProposal() {
        guard !isSaving, let proposal = draft?.proposal else { return }
        discardDraft()
        store.inbox.finish(proposal.id, .denied)
        let message = L10n.format("skills.proposal.declined", proposal.name)
        notice = message
        announce(message)
    }

    /// A fresh click or Space on the button, 0.4 s after the question came up. Never Return, a repeat, voice or an agent's press.
    @discardableResult
    func confirmProposal() -> Task<Void, Never>? {
        guard !isSaving, let current = draft, let proposal = current.proposal, let question = current.question,
              current.hasReviewedExactBytes(), current.confirmsAssignments || !current.needsAssignmentConfirmation else { return nil }
        guard uptime() - question.shownAt < CommandPanelController.confirmTimeout else {
            expireQuestion()
            return nil
        }
        guard DeliberateDecisionInput.admits(currentInput(), shownAt: question.shownAt, now: uptime(), voiceOver: isVoiceOverRunning(),
                                             minimumAge: CommandPanelController.confirmReturnDelay) else {
            if !question.isAttemptRefused {
                draft?.question?.isAttemptRefused = true
                announce(SkillProposalText.attemptRefused(isRemoval: proposal.isRemoval))
            }
            return nil
        }
        guard store.inbox.beginSaving(proposal.id) else {
            store.inbox.finish(proposal.id, .interrupted)
            return nil
        }
        isSaving = true
        questionTimeout?.cancel()
        return Task {
            defer { isSaving = false }
            do {
                let message = try await carryOut(current, proposal)
                store.inbox.finish(proposal.id, .done)
                draft = nil
                query = ""
                await reload(select: proposal.name)
                notice = message
                announce(message)
            } catch {
                await proposalFailed(proposal, error)
            }
        }
    }

    /// The library asks for the version and for the agent's right once more, right before every effect.
    private func carryOut(_ draft: SkillDraftState, _ proposal: SkillProposal) async throws -> String {
        let isAllowed = store.inbox.permission(of: proposal.id)
        if draft.isRemoval {
            guard let base = draft.base else { throw SkillLibraryError.notFound(proposal.name) }
            let erased = try await store.remove(base: base, isAllowed: isAllowed)
            return L10n.format(erased ? "skills.notice.removed" : "skills.notice.removed_partly", proposal.name)
        }
        guard let markdown = draft.reviewedMarkdown, let assignments = draft.reviewedAssignments else { throw SkillLibraryError.unchanged }
        let saved = if let base = draft.base {
            try await store.update(base: base, markdown: markdown, assignments: assignments, isAllowed: isAllowed)
        } else {
            try await store.approve(markdown: markdown, assignments: assignments, isAllowed: isAllowed)
        }
        return L10n.format("skills.notice.saved", saved.document.name, String(saved.revision.revision))
    }

    private func proposalFailed(_ proposal: SkillProposal, _ error: Error) async {
        switch error as? SkillLibraryError {
        case .proposalWithdrawn:
            draft = nil
            store.inbox.finish(proposal.id, .interrupted)
            await reload()
            report(error)
        case .changedUnderneath, .notFound:
            draft = nil
            await reload()
            endOutdated(proposal)
        case .verificationPending, .restoreFailed, .reapprovalNeeded:
            // Part of it may have happened, so nobody may simply try again.
            draft = nil
            store.inbox.finish(proposal.id, .failed(.unreadable))
            await reload()
            report(error)
        default:
            // Nothing was changed.
            store.inbox.saveFailed(proposal.id)
            guard store.inbox.isAllowed(proposal.id) else {
                draft = nil
                return report(SkillLibraryError.proposalWithdrawn)
            }
            let message = Self.describe(error)
            draft?.question = nil
            draft?.errorMessage = message
            announce(message)
        }
    }

    private func endOutdated(_ proposal: SkillProposal) {
        store.inbox.finish(proposal.id, .failed(.outdated))
        let message = L10n.format("skills.proposal.outdated", proposal.name)
        problem = message
        announce(message)
    }

    /// After every change of `draft`.
    func proposalDraftChanged(from old: SkillDraftState?) {
        if old?.question != nil, draft?.question == nil { questionTimeout?.cancel() }
        // Closed without a decision, unless the proposal is already gone.
        if let id = old?.proposal?.id, draft?.proposal?.id != id { store.inbox.endReview(id) }
    }
}
