import Foundation
import GlideCore

/// Single doorway from the command bar (`/` list, slash Enter, explicit voice command) to the shared private review
/// (`SkillReviewWindow`). Uses the exact integrity-verified revisions returned by `SkillLibraryStore`, passes trailing
/// arguments verbatim as literal data, and sends zero content to the model before consent.
@MainActor
final class SkillCommandLauncher {
    let library: SkillLibrary
    private let panel: CommandPanelController
    private let gate: SkillCommandGate?
    private let speechLocale: @MainActor () -> String
    private let isBusyElsewhere: @MainActor () -> Bool
    private let stopAll: @MainActor () -> Void

    init(
        library: SkillLibrary,
        panel: CommandPanelController,
        gate: SkillCommandGate? = nil,
        speechLocale: @escaping @MainActor () -> String = { "pl-PL" },
        isBusyElsewhere: @escaping @MainActor () -> Bool = { false },
        stopAll: @escaping @MainActor () -> Void = {}
    ) {
        self.library = library
        self.panel = panel
        self.gate = gate
        self.speechLocale = speechLocale
        self.isBusyElsewhere = isBusyElsewhere
        self.stopAll = stopAll
    }

    var hasStoppableWork: Bool { panel.isVerifyingSkill || panel.hasPendingSkillStartConsent || library.review?.model?.isWorking == true }

    var isEnabled: Bool { library.review != nil }

    func isSkillCommand(_ rawInput: String) -> Bool { SkillInvocationParser.isSkillCommand(rawInput, startsSkills: isEnabled) }

    /// Wires the command bar's public start consent card into a `SkillReviewSetup` when the caller did not supply one.
    static func wiringBarStartCard(into setup: SkillReviewSetup, panel: CommandPanelController) -> SkillReviewSetup {
        var copy = setup
        if copy.barStartCard == nil {
            copy.barStartCard = { [weak panel] summary in
                guard let panel else { return .declined }
                return await panel.askSkillStartConsent(summary: summary)
            }
        }
        if copy.cancelBarStartCard == nil {
            copy.cancelBarStartCard = { [weak panel] in
                panel?.cancelSkillStartConsent()
            }
        }
        return copy
    }

    /// Connects the command bar's local `/` list, selection handler, and skill interruption gate to this launcher.
    func attachToPanel() {
        panel.isSkillLauncherEnabled = { [weak self] in self?.isEnabled ?? false }
        panel.skillCandidatesProvider = { [weak self] in
            guard let self, self.isEnabled else { return nil }
            return await self.verifiedCandidates()
        }
        panel.skillInputGate = { [weak self] input, source in
            guard let self, let gate = self.gate else { return .pass }
            // Nothing from the `/` list reaches the bar's model, so an open file sheet doesn't matter here.
            let answer = gate.takes(input, source: source)
            return answer == .sheetOpen ? .pass : answer
        }
        panel.onSkillSelectedFromSlash = { [weak self] candidate, args, rawInput, isStillCurrent in
            guard let self else { return false }
            return await self.openVerified(candidate, args: args, rawInput: rawInput, isStillCurrent: isStillCurrent)
        }
    }

    /// Loads only integrity-verified skills from the library store. Unverified drafts are never returned.
    func verifiedCandidates() async -> [SkillSlashCandidate] {
        guard let snapshots = try? await library.store.verifiedSkills() else { return [] }
        return snapshots.map {
            SkillSlashCandidate(
                name: $0.document.name,
                description: $0.document.description,
                revision: $0.revision.revision,
                combinedDigest: $0.revision.combinedDigest
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// First of all for spoken words. True: they were begun while a skill was at work that is over by now, so nobody gets them and
    /// the user hears to say them again. "Stop" still stops whatever there is.
    func dropsLateWords(_ words: String, begun: SkillUtterance?) -> Bool {
        guard let gate, gate.isTooLate(words, begun: begun) else { return false }
        panel.clearVoiceTranscribing()
        if StandbyUtteranceRouter.isStopPhrase(StandbyUtteranceRouter.normalizePhrase(words)) {
            stopAll()
        } else if let token = panel.currentQuestionToken() {
            // The bar shows no other note over a question. Not even "no" answers it.
            panel.showVoiceApproveByClick(token: token)
        } else {
            panel.showLocalFeedback(L10n.tr("skills.run.late_words"), error: true)
        }
        return true
    }

    /// Handle active decisions and interruptions before any command or alias can reach a model. After `sheetOpen` the caller
    /// asks `waitsForSheet` before it lets the command go on.
    func interceptPriority(_ rawInput: String, source: InputSource) -> SkillCommandGate.Answer {
        // 1. Stop always has highest priority while a question is open or a skill is running/waiting.
        let normalizedStop = StandbyUtteranceRouter.normalizePhrase(rawInput)
        if StandbyUtteranceRouter.isStopPhrase(normalizedStop),
           panel.hasPendingConfirmation || hasStoppableWork {
            panel.clearVoiceTranscribing()
            panel.cancelSkillLaunch()
            stopAll()
            return .stopped
        }

        // 2. An open decision card takes precedence over voice words (including "tak") and explicit skill commands.
        if panel.hasPendingConfirmation {
            let isExplicitSkill = isSkillCommand(rawInput)
            // While skills can't be started, other words than yes or no change the task under way, as they always did.
            let mayApprove = source == .voice && (isEnabled || RiskGate.isYes(rawInput)
                || StandbyUtteranceRouter.isDeclinePhrase(normalizedStop, localeIdentifier: speechLocale()))
            if mayApprove || isExplicitSkill || panel.hasPendingSkillStartConsent {
                panel.clearVoiceTranscribing()
                if let token = panel.currentQuestionToken() {
                    if source == .voice, StandbyUtteranceRouter.isDeclinePhrase(normalizedStop, localeIdentifier: speechLocale()) {
                        panel.declineQuestion(token: token)
                    } else {
                        panel.showVoiceApproveByClick(token: token)
                    }
                }
                return .held
            }
        }

        // 3. Running or paused skill gate takes any command before a new skill could start.
        if let gate {
            let answer = gate.takes(rawInput, source: source)
            if answer != .pass {
                panel.clearVoiceTranscribing()
                if answer == .held {
                    panel.showLocalFeedback(L10n.tr("skills.run.bar_paused"), error: false)
                }
                return answer
            }
        }

        return .pass
    }

    /// For an ordinary task, which looks at the whole screen. False: no skill left a file sheet open, so go on at once. True: it
    /// looks again first, and then either `goOn` runs, or the user hears to close the sheet and gets the words back. Stop or
    /// another command meanwhile drops it.
    func waitsForSheet(keeping words: String? = nil, goOn: @escaping @MainActor () -> Void) -> Bool {
        guard library.review?.sheets?.mayBeOpen == true else { return false }
        panel.clearVoiceTranscribing()
        let generation = panel.beginSkillLaunch()
        Task { [weak self] in
            guard let self, await sheetIsGone(keeping: words, generation: generation) else { return }
            goOn()
        }
        return true
    }

    private func sheetIsGone(keeping words: String?, generation: Int) async -> Bool {
        let isGone = await library.review?.sheets?.isGone() ?? true
        let isCurrent = panel.skillLaunchGeneration == generation
        panel.finishSkillLaunch(generation)
        if isGone, isCurrent, !panel.hasPendingConfirmation { return true }
        if let words { panel.preserveDraftIfEmpty(words) }
        if isCurrent, !isGone { panel.showLocalFeedback(L10n.tr("skills.file.sheet_open"), error: true) }
        return false
    }

    /// Synchronously intercepts explicit slash or voice skill commands in `AppDelegate.submitToAgent`
    /// and dispatches them through the exact same `handleRawInput` path used by tests.
    func interceptExplicitCommand(
        _ rawInput: String,
        source: InputSource,
        preserveDraft: @escaping @MainActor (String) -> Void = { _ in }
    ) -> Bool {
        guard isSkillCommand(rawInput) else { return false }
        panel.clearVoiceTranscribing()
        let generation = panel.beginSkillLaunch()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { panel.finishSkillLaunch(generation) }
            await handleRawInput(rawInput, source: source, preserveDraft: preserveDraft,
                                 isStillCurrent: { [weak self] in self?.panel.skillLaunchGeneration == generation })
        }
        return true
    }

    /// Handles raw input (typed or synthetic voice) BEFORE alias expansion and model submission.
    /// Returns `true` when input was intercepted (Stop priority, open question priority, skill gate,
    /// explicit skill command, or refusal), and `false` when it is ordinary text/commands.
    @discardableResult
    func handleRawInput(
        _ rawInput: String,
        source: InputSource,
        preserveDraft: @escaping @MainActor (String) -> Void = { _ in },
        isStillCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        guard isStillCurrent() else { return true }
        let answer = interceptPriority(rawInput, source: source)
        if answer == .sheetOpen {
            guard await sheetIsGone(keeping: rawInput, generation: panel.beginSkillLaunch()) else { return true }
            return await handleRawInput(rawInput, source: source, preserveDraft: preserveDraft, isStillCurrent: isStillCurrent)
        }
        guard answer == .pass else { return true }

        // 4. Parse explicit `/` or voice skill command on raw input BEFORE aliases.
        guard isSkillCommand(rawInput) else {
            return false
        }

        panel.clearVoiceTranscribing()
        guard isEnabled else {
            refuse(.unavailable, rawInput: rawInput, preserveDraft: preserveDraft)
            return true
        }
        guard !isBusyElsewhere(), library.review?.model?.isWorking != true else {
            refuse(.busy, rawInput: rawInput, preserveDraft: preserveDraft)
            return true
        }

        let candidates = await verifiedCandidates()
        // Re-check command currency, active cards, and busy state after async read.
        // A question that opened meanwhile takes the turn, not the words. After Stop or another command they are not wanted.
        guard isStillCurrent() else {
            if panel.hasPendingConfirmation { preserveDraft(rawInput) }
            return true
        }
        if panel.hasPendingConfirmation {
            preserveDraft(rawInput)
            if let token = panel.currentQuestionToken() {
                panel.showVoiceApproveByClick(token: token)
            }
            return true
        }
        guard isEnabled else {
            refuse(.unavailable, rawInput: rawInput, preserveDraft: preserveDraft)
            return true
        }
        guard !isBusyElsewhere(), library.review?.model?.isWorking != true else {
            refuse(.busy, rawInput: rawInput, preserveDraft: preserveDraft)
            return true
        }

        let resolution = SkillInvocationParser.resolve(rawInput, candidates: candidates)
        switch resolution {
        case .notSkillCommand:
            return false
        case .selected(let candidate, let args):
            let opened = await openVerified(candidate, args: args, rawInput: rawInput, isStillCurrent: isStillCurrent)
            if !opened, isStillCurrent() || panel.hasPendingConfirmation { preserveDraft(rawInput) }
            return true
        case .refused(let refusal):
            refuse(refusal, rawInput: rawInput, preserveDraft: preserveDraft)
            return true
        }
    }

    /// Re-verifies the exact revision chosen from the list or voice command and opens the single private review window.
    /// Re-checks busy state, pending cards, and command currency after async verification.
    /// Sends zero data to any model before consent.
    @discardableResult
    func openVerified(
        _ candidate: SkillSlashCandidate,
        args: String,
        rawInput: String,
        isStillCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard isStillCurrent() else { return false }
        guard let review = library.review else {
            showError(CommandPanelController.describeSkillRefusal(.unavailable), rawInput: rawInput)
            return false
        }
        guard !panel.hasPendingConfirmation, !isBusyElsewhere(), review.model?.isWorking != true else {
            showError(CommandPanelController.describeSkillRefusal(.busy), rawInput: rawInput)
            return false
        }
        let byteCount = args.utf8.count
        if byteCount > SkillReviewRequest.maxBytes {
            showError(CommandPanelController.describeSkillRefusal(.tooLong(bytes: byteCount, limit: SkillReviewRequest.maxBytes)), rawInput: rawInput)
            return false
        }
        guard let snapshot = try? await library.store.readVerified(name: candidate.name) else {
            await library.reload()
            if isStillCurrent() {
                showError(CommandPanelController.describeSkillRefusal(.changed), rawInput: rawInput)
            }
            return false
        }
        // Re-check currency, review availability, open cards, and busy state after the async read.
        guard isStillCurrent() else { return false }
        guard let currentReview = library.review, currentReview === review else {
            showError(CommandPanelController.describeSkillRefusal(.unavailable), rawInput: rawInput)
            return false
        }
        guard !panel.hasPendingConfirmation, !isBusyElsewhere(), currentReview.model?.isWorking != true else {
            showError(CommandPanelController.describeSkillRefusal(.busy), rawInput: rawInput)
            return false
        }
        guard snapshot.document.name == candidate.name,
              snapshot.revision.revision == candidate.revision,
              snapshot.revision.combinedDigest == candidate.combinedDigest else {
            await library.reload()
            if isStillCurrent() {
                showError(CommandPanelController.describeSkillRefusal(.changed), rawInput: rawInput)
            }
            return false
        }
        let request = SkillReviewRequest(origin: .library, goal: args)
        let opened = currentReview.open(snapshot, request: request)
        if !opened {
            let asksThere = currentReview.confirmsDiscard || currentReview.confirmsCopyRemoval
            showError(asksThere ? L10n.tr("skills.slash.error.other_review") : CommandPanelController.describeSkillRefusal(.busy), rawInput: rawInput)
        }
        return opened
    }

    private func refuse(_ refusal: SkillInvocationRefusal, rawInput: String, preserveDraft: @MainActor (String) -> Void) {
        preserveDraft(rawInput)
        showError(CommandPanelController.describeSkillRefusal(refusal), rawInput: rawInput)
    }

    /// The words go back into the field, unless something else is in it. Then the user hears that they are gone.
    private func showError(_ message: String, rawInput: String) {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let isTaken = ![trimmed(rawInput), ""].contains(trimmed(panel.model.input))
        panel.showLocalFeedback(isTaken ? message + " " + L10n.tr("skills.slash.error.repeat") : message, error: true)
    }
}
