import CoreGraphics
import Foundation

/// When macOS itself last saw a key, a click, a drag or a scroll. No monitor hears of a password being typed, nor of what happens
/// while a menu is open or a window is dragged.
enum SystemInput {
    /// Without a move alone. A modifier is a key too, and a button held for long is somebody when it comes up.
    static let kinds: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                       .leftMouseUp, .rightMouseUp, .otherMouseUp,
                                       .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
    /// An event of ours needs a moment to get there.
    private static let delay: TimeInterval = 0.1

    /// What macOS counted beyond our own events from one look to the next. Its times alone tell only about the last event of a kind, and
    /// one of ours can stand right beside the user's or after it.
    struct Counts {
        private static let retryDelay: TimeInterval = 0.004
        private var known: [CGEventType: (own: Int, all: Int)] = [:]
        private var other = -TimeInterval.infinity

        mutating func secondsSinceLast(now: @autoclosure () -> TimeInterval, own: (CGEventType) -> (count: Int, age: TimeInterval),
                                       system: (CGEventType) -> (count: Int, age: TimeInterval),
                                       wait: (TimeInterval) -> Void = { _ in }) -> TimeInterval {
            let baseline = known
            func sample(at time: TimeInterval) -> Bool {
                var retry = false
                for kind in kinds {
                    let ours = own(kind), all = system(kind)
                    let before = baseline[kind] ?? (ours.count, all.count)
                    let posted = ours.count - before.own
                    let seen = all.count - before.all
                    known[kind] = (ours.count, all.count)

                    if seen < 0 || posted < 0 || all.age.isNaN || all.age < 0 {
                        other = time
                    } else if seen > posted || all.age < ours.age - delay {
                        other = max(other, time - all.age)
                    } else if seen < posted || (posted > 0 && ours.age <= Self.retryDelay && all.age > ours.age) {
                        // A user's key can balance the counts while our latest post is still on its way.
                        retry = true
                    }
                }
                return retry
            }

            var time = now()
            if sample(at: time) {
                // One pause for all kinds. Posting also runs on the main actor, so no new posts can slip in.
                wait(Self.retryDelay)
                time = now()
                _ = sample(at: time)
            }
            return time - other
        }

        @MainActor
        mutating func secondsSinceLast() -> TimeInterval {
            let clock = ProcessInfo.processInfo
            return secondsSinceLast(now: clock.systemUptime, own: {
                (SyntheticInput.postCount[$0] ?? 0, SyntheticInput.lastPostUptime[$0].map { clock.systemUptime - $0 } ?? .infinity)
            }, system: {
                (Int(CGEventSource.counterForEventType(.combinedSessionState, eventType: $0)),
                 CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0))
            }, wait: Thread.sleep(forTimeInterval:))
        }
    }
}
