import CoreGraphics
import Foundation

/// Ticket 05 of Preview 11: a candidate for telling the hand drawing back after "yes" from the user taking the mouse.
/// Lives with the tests only. The app doesn't use it, and the limits are guesses until they are measured in manual trials.
///
/// It can't know what the user means, only how long the pointer keeps moving. While that is undecided the next action
/// waits, so a deliberate move is never overtaken by one.
struct ConsentMovement {
    struct Limits {
        /// The longest movement after the answer that still counts as drawing the hand back.
        var withdrawal: TimeInterval = 0.6
        /// A gap this long between two moves ends a movement.
        var stillness: TimeInterval = 0.15
        /// Drawing back starts at most this long after the answer.
        var latestStart: TimeInterval = 1.0
        /// Travel up to this is a tremor (as in `UserActivityMonitor`).
        var tremor: CGFloat = 6
    }

    enum Verdict: String { case go, wait, stop }

    private struct Movement {
        var start: TimeInterval
        var last: TimeInterval
        var distance: CGFloat
    }

    private let limits: Limits
    private var answeredAt: TimeInterval?
    private var movement: Movement?
    private var drewBack = false
    private var stopped = false

    init(limits: Limits = Limits()) { self.limits = limits }

    mutating func answered(at time: TimeInterval) { answeredAt = time }

    mutating func moved(_ distance: CGFloat, at time: TimeInterval) {
        if var current = movement, time - current.last <= limits.stillness {
            current.last = time
            current.distance += distance
            movement = current
        } else {
            if let answeredAt, let earlier = movement, earlier.last > answeredAt, earlier.distance > limits.tremor {
                drewBack = true // Only one movement after an answer is forgiven.
            }
            movement = Movement(start: time, last: time, distance: distance)
        }
        guard let answeredAt, let movement, movement.distance > limits.tremor else { return }
        let start = max(movement.start, answeredAt)
        if drewBack || start - answeredAt > limits.latestStart || time - start > limits.withdrawal { stopped = true }
    }

    /// A click, a scroll or a key in another app is never a hand drawing back.
    mutating func clickedOrTyped() {
        if answeredAt != nil { stopped = true }
    }

    /// Whether the next action may run now.
    func verdict(at time: TimeInterval) -> Verdict {
        if stopped { return .stop }
        guard answeredAt != nil else { return .wait }
        guard let movement, movement.distance > limits.tremor, time - movement.last <= limits.stillness else { return .go }
        return .wait
    }
}
