import Foundation
import GlideCore

/// One form and the copies of pictures it got. The same picture given twice is two copies.
struct SkillKeptForm: Identifiable, Equatable {
    struct Copy: Identifiable, Equatable {
        let id: UUID
        let record: SkillImageRecord
        /// The form was seen with a chosen file after it got this one.
        var isChosen = false
        /// Not the approved picture any more.
        var isDamaged = false
    }

    let id = UUID()
    let window: String
    let target: SkillReviewTarget
    var copies: [Copy]

    func isForm(of plan: SkillReviewPlan) -> Bool { window == plan.windowIdentity && target == plan.target }

    /// The form may still read these. A copy it surely took replaced every earlier one.
    var inUse: ArraySlice<Copy> { copies[(copies.lastIndex(where: \.isChosen) ?? 0)...] }
    /// Then the user mustn't save before choosing the file again. Otherwise nothing speaks against saving.
    var isDamaged: Bool { inUse.contains(where: \.isDamaged) }
}

/// Remembers every file sheet that a run opened and nobody saw close, also after the run and its window are gone. An ordinary
/// task looks at the whole screen, and a sheet lists the user's files, so until all of them are gone no such task may start.
@MainActor
final class SkillSheetGuard {
    /// A window that doesn't answer counts as open, and nobody waits for it longer than this.
    var patience: Duration = .seconds(2)
    private let hands: any SkillFileHands
    /// Each window by itself, with the number of the last sheet opened over it.
    private var open: [SkillWindowHandle: Int] = [:]
    private var last = 0

    init(hands: any SkillFileHands) { self.hands = hands }

    /// Or nobody can tell.
    var mayBeOpen: Bool { !open.isEmpty }

    func opened(over window: SkillWindowHandle) {
        last += 1
        open[window] = last
    }

    /// Only for the sheet over this window. One over another window is still open.
    func closed(over window: SkillWindowHandle) { open[window] = nil }

    /// Asks about every one of them once, because something wants to go on. An answer that comes late still counts for the sheet
    /// it was asked about, never for one opened since.
    func isGone() async -> Bool {
        guard mayBeOpen else { return true }
        let answers = open.map { window, number in
            Task {
                let look = await hands.sheet(over: window)
                if look == .none, open[window] == number { closed(over: window) }
            }
        }
        let (done, finish) = AsyncStream.makeStream(of: Void.self)
        Task {
            for answer in answers { await answer.value }
            finish.finish()
        }
        let limit = Task { [patience] in
            try? await Task.sleep(for: patience)
            finish.finish()
        }
        for await _ in done {}
        limit.cancel()
        return !mayBeOpen
    }
}
