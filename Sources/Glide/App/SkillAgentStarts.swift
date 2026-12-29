import Foundation
import GlideCore

/// One start an agent asked for, from the moment the user opened its review to its end. The review asks it before every
/// reading and effect. The agent learns only where it is, never what is in it.
@MainActor
final class SkillAgentRequest {
    /// How long the review may lie there untouched. The questions before and after it have their own 60 s.
    static let idleLimit: TimeInterval = 15 * 60

    /// Everything the agent sent, for the private window.
    let start: MCPSkillStart
    private let checkPermit: @Sendable () -> Bool
    private let send: @Sendable (MCPSkillStage) -> Void
    private let now: @MainActor () -> TimeInterval
    private let sleep: @MainActor (Duration) async -> Void

    private(set) var end: MCPSkillEnd?
    private var waiter: CheckedContinuation<MCPSkillEnd, Never>?
    private var idle: Task<Void, Never>?
    private var lastActivity: TimeInterval
    /// A run began, so the form may already be different.
    var hasRun = false

    init(start: MCPSkillStart, checkPermit: @escaping @Sendable () -> Bool, report: @escaping @Sendable (MCPSkillStage) -> Void,
         now: @escaping @MainActor () -> TimeInterval, sleep: @escaping @MainActor (Duration) async -> Void) {
        self.start = start
        self.checkPermit = checkPermit
        send = report
        self.now = now
        self.sleep = sleep
        lastActivity = now()
    }

    /// The agent is connected and has every consent this start needs, right now.
    var isAllowed: Bool { checkPermit() }

    func report(_ stage: MCPSkillStage) {
        guard end == nil else { return }
        noteActivity()
        send(stage)
    }

    /// Only the first end counts.
    func finish(_ end: MCPSkillEnd) {
        guard self.end == nil else { return }
        // Nobody may read a refusal as "nothing happened" once a run has begun.
        let end = hasRun && [.denied, .expired, .failed(.skillChanged)].contains(end) ? .failed(.incomplete) : end
        self.end = end
        idle?.cancel()
        idle = nil
        waiter?.resume(returning: end)
        waiter = nil
    }

    func value() async -> MCPSkillEnd {
        if let end { return end }
        return await withCheckedContinuation { waiter = $0 }
    }

    /// The user does something in the review.
    func noteActivity() { lastActivity = now() }

    /// `isReviewing`: false while a question or a run is there. The time counts again from its end.
    func watchIdle(isReviewing: @escaping @MainActor () -> Bool, onIdle: @escaping @MainActor () -> Void) {
        idle?.cancel()
        idle = Task { [weak self] in
            while let self, self.end == nil, !Task.isCancelled {
                if !isReviewing() { self.noteActivity() }
                let left = self.lastActivity + Self.idleLimit - self.now()
                guard left > 0 else { return onIdle() }
                await self.sleep(.seconds(left))
            }
        }
    }
}

/// What holds back a start that an agent asks for. The user's own start doesn't ask this: here nobody at the Mac wanted a card
/// right now, so it must not come over their words or another decision. The app and the tests use this one condition.
@MainActor
struct SkillAgentStartGate {
    let panel: CommandPanelController
    let library: SkillLibrary
    /// A task, a command, a question, a clip or a pairing card.
    var isBusyElsewhere: @MainActor () -> Bool
    /// The microphone is open for the user, or about to be.
    var isVoiceCaptureActive: @MainActor () -> Bool
    /// The shortcut for talking is held, or its words are still on their way.
    var isShortcutSessionActive: @MainActor () -> Bool
    /// Words already said are still being worked out. The bar stops showing that after a while, however long it takes.
    var isRecognizingWords: @MainActor () -> Bool
    /// Standby heard its phrase and waits for the command.
    var isStandbyListeningForCommand: @MainActor () -> Bool

    /// Asked before the card, and again after every wait. It only looks.
    var isBusy: Bool { isWorking || panel.hasKeyboard || !panel.model.input.isEmpty }

    /// The same for a task from an agent (contract, section 2). The user may be away: words left in the bar and open windows don't hold
    /// it back, an open review does.
    var isBusyForTask: Bool { isWorking || library.review?.isFreeForAgent == false }

    private var isWorking: Bool {
        isBusyElsewhere() || panel.hasPendingConfirmation || panel.isVerifyingSkill
            || isVoiceCaptureActive() || isShortcutSessionActive() || isStandbyListeningForCommand()
            || isRecognizingWords() || panel.model.isListening || panel.model.settlingTranscript != nil
            // An edit, an import or the review of a proposal.
            || library.isBusy
    }
}

/// Starts asked for over MCP. A card on the bar asks whether to open the review, and from there on it is the same review, the
/// same question and the same run as for the user's own start. While that card waits, only the approved skill itself was read:
/// nothing of the Shelf and no form. Opening the review reads the entries the agent pointed at, and a form still waits until
/// the user points to its window.
@MainActor
final class SkillAgentStarts: MCPSkillStarter {
    private let library: SkillLibrary
    private let panel: CommandPanelController
    private let shelf: NoteArchive
    let gate: SkillAgentStartGate
    /// One start at a time, also while its skill is being read.
    private var isTaken = false
    /// Replaced by tests. The time goes on while the Mac sleeps.
    var now: @MainActor () -> TimeInterval = { TimeInterval(MCPClock.now()) / 1e9 }
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    init(gate: SkillAgentStartGate, shelf: NoteArchive) {
        self.gate = gate
        library = gate.library
        panel = gate.panel
        self.shelf = shelf
    }

    func startSkillForMCP(_ start: MCPSkillStart, checkPermit: @escaping @Sendable () -> Bool,
                          report: @escaping @Sendable (MCPSkillStage) -> Void) async -> MCPSkillEnd {
        guard let review = library.review, review.offersRuns else { return .failed(.unsupported) }
        guard !isTaken, isFree(review) else { return .failed(.busy) }
        isTaken = true
        defer { isTaken = false }

        /// The user has just pressed the button.
        func tellNothingOpened(_ end: MCPSkillEnd) -> MCPSkillEnd {
            if isFree(review) { panel.showLocalFeedback(L10n.tr("skills.agent.changed"), error: true) }
            return end
        }
        func verified() async -> Result<VerifiedSkillSnapshot, MCPSkillEndError> {
            guard let skill = await library.store.snapshotForMCP(name: start.name, checkPermit: checkPermit) else {
                return .failure(.init(end: checkPermit() ? .failed(.skillUnavailable) : .interrupted))
            }
            guard checkPermit() else { return .failure(.init(end: .interrupted)) }
            // The number alone would also fit another skill added again under the same name.
            return library.store.versionKey.version(of: skill.revision) == start.version ? .success(skill) : .failure(.init(end: .failed(.skillChanged)))
        }

        let skill: VerifiedSkillSnapshot
        switch await verified() {
        case .success(let found): skill = found
        case .failure(let error): return error.end
        }
        let roles = SkillReviewPlan.needs(of: skill.revision.assignments).roles
        guard start.materials.allSatisfy({ roles.contains($0.role) }) else { return .failed(.roleRefused) }
        guard isFree(review) else { return .failed(.busy) }

        switch await panel.askSkillStartConsent(summary: SkillPublicSummary(source: .agent, materials: start.materials.count), opensReview: true) {
        case .busy: return .failed(.busy)
        case .expired: return .expired
        case .declined: return checkPermit() ? .denied : .interrupted
        case .approved: break
        }
        // The card may have waited for a minute.
        guard checkPermit() else { return .interrupted }
        guard isFree(review) else { return .failed(.busy) }
        // Nobody may have looked since a run left its file sheet. That is a look at another window, so never before the card.
        guard await review.sheets?.isGone() != false else {
            guard checkPermit() else { return .interrupted }
            // The user has just pressed the button, so they hear why nothing opens. Not over words of theirs.
            if isFree(review) { panel.showLocalFeedback(L10n.tr("skills.file.sheet_open"), error: true) }
            return .failed(.busy)
        }
        switch await verified() {
        case .success(let current) where current == skill: break
        case .success: return tellNothingOpened(.failed(.skillChanged))
        case .failure(let error): return error.end == .interrupted ? error.end : tellNothingOpened(error.end)
        }
        guard isFree(review) else { return .failed(.busy) }

        let request = SkillAgentRequest(start: start, checkPermit: checkPermit, report: report, now: now, sleep: sleep)
        guard review.open(skill, request: SkillReviewRequest(origin: .agent(name: start.client ?? L10n.tr("mcp.settings.unnamed")),
                                                             goal: start.goal, arguments: start.arguments), agent: request),
              let model = review.model else { return .failed(.busy) }
        request.report(.inReview)
        return await withTaskCancellationHandler {
            await model.takeMaterials { [shelf] in await shelf.materialForSkill(id: $0, checkPermit: checkPermit) }
            return await request.value()
        } onCancel: {
            // The client cancelled or left, or the user took a consent back.
            Task { @MainActor [weak model] in model?.endAgentRequest(.interrupted) }
        }
    }

    private struct MCPSkillEndError: Error { let end: MCPSkillEnd }

    private func isFree(_ review: SkillReviewWindow) -> Bool { review.isFreeForAgent && !gate.isBusy }
}
