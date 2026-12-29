import GlideCore

/// What an utterance keeps from its beginning, however late its words come: which run of a skill was at work, and how many had
/// begun until then (`SkillReviewModel.runsBegun`).
struct SkillUtterance: Equatable {
    let run: Int?
    let begun: Int

    /// A run was at work at some moment since this utterance began, and it is over `now`. Its words may have been meant for that
    /// run, so nobody gets them, and least of all the next skill. A run that began later and is still at work asks about them
    /// (`SkillCommandGate.takes`).
    func isLate(_ now: SkillUtterance) -> Bool { self != now && (run != nil || now.run != begun + 1) }
}

/// Where the bar, the voice and the user's hands meet a skill at work. While it works or waits, no command reaches local
/// commands or the bar's model: it is kept in the skill's own private window until the user decides there.
@MainActor
final class SkillCommandGate {
    private let skill: @MainActor () -> SkillReviewModel?
    private let expand: @MainActor (String) -> AppSettings.CommandRequest
    private let sheets: @MainActor () -> SkillSheetGuard?

    init(skill: @escaping @MainActor () -> SkillReviewModel?, expand: @escaping @MainActor (String) -> AppSettings.CommandRequest,
         sheets: @escaping @MainActor () -> SkillSheetGuard? = { nil }) {
        self.skill = skill
        self.expand = expand
        self.sheets = sheets
    }

    enum Answer: Equatable {
        /// Not about a skill: everything goes on as without one.
        case pass
        case stopped
        case held
        /// The skill is over, but as far as anybody knows its file sheet may still be open, and an ordinary task would look at it.
        case sheetOpen
    }

    /// `input`: the user's words as they came, before any shortcut of theirs is expanded.
    func takes(_ input: String, source: InputSource) -> Answer {
        let skill = skill()
        if let skill, skill.isWorking, StandbyUtteranceRouter.isStopPhrase(StandbyUtteranceRouter.normalizePhrase(input)) {
            skill.stopRun()
            return .stopped
        }
        if leavesSkillsAlone(input) { return .pass }
        if skill?.hold(input, source: source) == true { return .held }
        // Another skill reads only its own form.
        return sheets()?.mayBeOpen == true && SkillInvocationParser.parseExplicitCommand(input) == nil ? .sheetOpen : .pass
    }

    /// Hiding the bar and clearing the drawings touch nothing of a skill.
    private func leavesSkillsAlone(_ input: String) -> Bool {
        guard case .text(let text) = expand(input) else { return false }
        switch LocalCommand.recognize(text) {
        case .glide(.hideBar), .glide(.clearDrawings): return true
        default: return false
        }
    }

    /// For an utterance that begins now.
    var utterance: SkillUtterance { SkillUtterance(run: skill()?.runAtWork, begun: SkillReviewModel.runsBegun) }

    private func isLate(_ begun: SkillUtterance?) -> Bool { begun?.isLate(utterance) ?? false }

    /// Whether nobody may get these spoken words.
    func isTooLate(_ input: String, begun: SkillUtterance?) -> Bool { isLate(begun) && !leavesSkillsAlone(input) }

    /// A partial voice command must not appear on the bar before the user decides what to do with it, nor after its run is over.
    func transcript(_ text: String, begun: SkillUtterance?) -> String? {
        text.isEmpty || skill()?.canInterrupt == true || isLate(begun) ? nil : text
    }

    /// The user took the mouse or the keyboard in another app. When they let go, nothing goes on by itself.
    func userTookOver() { skill()?.userTookOver() }
}
