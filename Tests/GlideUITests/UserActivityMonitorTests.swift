import XCTest
@testable import Glide

@MainActor
final class UserActivityMonitorTests: XCTestCase {
    private func fakeMonitor() -> UserActivityMonitor {
        let monitor = UserActivityMonitor(now: { 10 }, sleep: { _ in try? await Task.sleep(for: .seconds(60)) })
        monitor.addGlobalMonitor = { _, _ in NSObject() }
        monitor.addLocalMonitor = { _, _ in NSObject() }
        monitor.removeMonitor = { _ in }
        return monitor
    }

    func testThePointerIsWatchedOnlyWhileTheAgentWorks() {
        let monitor = fakeMonitor()
        monitor.agentActive = true
        XCTAssertFalse(monitor.isWatchingPointerForTesting, "not started")
        monitor.agentActive = false
        monitor.start()
        XCTAssertFalse(monitor.isWatchingPointerForTesting)
        monitor.agentActive = true
        XCTAssertTrue(monitor.isWatchingPointerForTesting)
        monitor.start()
        monitor.agentActive = false
        XCTAssertFalse(monitor.isWatchingPointerForTesting)
        monitor.agentActive = true
        monitor.stop()
        XCTAssertFalse(monitor.isWatchingPointerForTesting)
    }

    // MARK: Whoever uses the Mac while remote access is on

    /// Events that exist only here: they are never posted.
    private func event(_ type: CGEventType, move: (Int64, Int64) = (0, 0), at time: TimeInterval = 10, from process: Int64 = 0, tag: Int64 = 0) throws -> NSEvent {
        let made: CGEvent
        switch type {
        case .keyDown, .flagsChanged:
            made = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: type == .keyDown ? 0 : 56, keyDown: true))
            made.type = type
        case .scrollWheel: made = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        default: made = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left))
        }
        made.setIntegerValueField(.mouseEventDeltaX, value: move.0)
        made.setIntegerValueField(.mouseEventDeltaY, value: move.1)
        made.setIntegerValueField(.eventSourceUnixProcessID, value: process) // Hardware events carry 0.
        made.setIntegerValueField(.eventSourceUserData, value: tag)
        made.timestamp = CGEventTimestamp(time * 1_000_000_000)
        return try XCTUnwrap(NSEvent(cgEvent: made))
    }

    func testRealInputIsWatchedApartFromTheTakeover() {
        let monitor = fakeMonitor()
        monitor.start()
        XCTAssertFalse(monitor.isWatchingRealInput)
        monitor.watchesRealInput = true
        XCTAssertTrue(monitor.isWatchingRealInput)
        XCTAssertFalse(monitor.isWatchingPointerForTesting, "the takeover watches only while the agent works, as before")
        monitor.agentActive = true
        monitor.watchesRealInput = false
        XCTAssertFalse(monitor.isWatchingRealInput)
        XCTAssertTrue(monitor.isWatchingPointerForTesting)
        monitor.watchesRealInput = true
        monitor.stop()
        XCTAssertFalse(monitor.isWatchingRealInput)
        XCTAssertFalse(monitor.isWatchingPointerForTesting)
    }

    func testOnlyAuxiliaryKeyPressesCountDuringRemoteAccess() throws {
        let monitor = fakeMonitor()
        var global: ((NSEvent) -> Void)?, local: ((NSEvent) -> NSEvent?)?
        monitor.addGlobalMonitor = { mask, handle in
            XCTAssertTrue(mask.contains(.systemDefined))
            global = handle
            return nil
        }
        monitor.addLocalMonitor = { mask, handle in
            XCTAssertTrue(mask.contains(.systemDefined))
            local = handle
            return nil
        }
        var count = 0
        monitor.onRealInput = { count += 1 }
        monitor.onUserTakeover = { XCTFail("personal task paused") }
        monitor.agentActive = true
        monitor.watchesRealInput = true
        func auxiliary(_ key: Int, subtype: Int16 = 8, state: Int = 0xA00, tag: Int64 = 0) throws -> NSEvent {
            let event = try XCTUnwrap(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 10,
                                             windowNumber: 0, context: nil, subtype: subtype, data1: key << 16 | state, data2: -1))
            let made = try XCTUnwrap(event.cgEvent)
            made.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            made.setIntegerValueField(.eventSourceUserData, value: tag)
            return try XCTUnwrap(NSEvent(cgEvent: made))
        }
        let outside = try XCTUnwrap(global), inside = try XCTUnwrap(local)
        for key in [0, 1, 2, 3, 7, 16] { // Volume, brightness, mute, play.
            let press = try auxiliary(key)
            outside(press)
            XCTAssertTrue(inside(press) === press)
        }
        XCTAssertEqual(count, 12)
        for subtype: Int16 in [1, 7, 11, 12] { outside(try auxiliary(0, subtype: subtype)) }
        outside(try auxiliary(0, state: 0xB00))
        outside(try auxiliary(0, state: 0))
        outside(try auxiliary(0, tag: SyntheticInput.eventTag))
        monitor.watchesRealInput = false
        outside(try auxiliary(2))
        XCTAssertEqual(count, 12)
    }

    func testEveryKindOfRealInputCounts() throws {
        let monitor = fakeMonitor()
        var count = 0, takeovers = 0
        monitor.onRealInput = { count += 1 }
        monitor.onUserTakeover = { takeovers += 1 }
        let kinds: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown, .flagsChanged]
        for kind in kinds { monitor.noteRealInput(try event(kind)) }
        XCTAssertEqual(count, 0, "not watching")
        monitor.watchesRealInput = true
        defer { monitor.stop() }
        for (number, kind) in kinds.enumerated() {
            monitor.noteRealInput(try event(kind))
            XCTAssertEqual(count, number + 1, "\(kind.rawValue)")
        }
        // Another program that clicks for somebody is somebody.
        monitor.noteRealInput(try event(.leftMouseDown, from: 99_999))
        XCTAssertEqual(count, kinds.count + 1)
        // Hyperglide itself isn't, by its mark or by its process.
        for kind in kinds + [.mouseMoved] {
            monitor.noteRealInput(try event(kind, move: (50, 0), tag: SyntheticInput.eventTag))
            monitor.noteRealInput(try event(kind, move: (50, 0), from: Int64(getpid())))
        }
        XCTAssertEqual(count, kinds.count + 1)
        XCTAssertEqual(takeovers, 0, "nothing is paused by it")
    }

    func testMovesCountFromTheSameSixPoints() throws {
        let monitor = fakeMonitor()
        var count = 0
        monitor.onRealInput = { count += 1 }
        monitor.watchesRealInput = true
        defer { monitor.stop() }
        for (time, move) in [(10.0, 3), (10.1, 3)] as [(TimeInterval, Int64)] { monitor.noteRealInput(try event(.mouseMoved, move: (move, 0), at: time)) }
        XCTAssertEqual(count, 0, "six points aren't more than six")
        monitor.noteRealInput(try event(.mouseMoved, move: (0, 1), at: 10.2))
        XCTAssertEqual(count, 1)
        // A slow drift never adds up.
        for step in 0..<20 { monitor.noteRealInput(try event(.mouseMoved, move: (5, 0), at: 20 + Double(step))) }
        XCTAssertEqual(count, 1)
        monitor.noteRealInput(try event(.leftMouseDragged, move: (7, 0), at: 60))
        XCTAssertEqual(count, 2)
    }

    /// The takeover sees what it saw before, whether or not remote access watches too.
    func testTheTakeoverWorksAsBefore() throws {
        for watches in [false, true] {
            let monitor = fakeMonitor()
            var takeovers = 0
            monitor.onUserTakeover = { takeovers += 1 }
            monitor.watchesRealInput = watches
            defer { monitor.stop() }
            monitor.handle(try event(.leftMouseDown), insideGlide: false)
            XCTAssertEqual(takeovers, 0, "the agent doesn't work")
            monitor.agentActive = true
            monitor.handle(try event(.keyDown), insideGlide: true)
            monitor.handle(try event(.mouseMoved, move: (6, 0)), insideGlide: false)
            monitor.noteRealInput(try event(.mouseMoved, move: (6, 0)))
            XCTAssertEqual(takeovers, 0)
            monitor.handle(try event(.mouseMoved, move: (1, 0), at: 10.1), insideGlide: false)
            XCTAssertEqual(takeovers, 1)
        }
    }

    // MARK: What the monitors can't see

    func testHalfOfTheMonitorsIsNotEnough() {
        for isGlobal in [true, false] {
            let monitor = fakeMonitor()
            if isGlobal { monitor.addGlobalMonitor = { _, _ in nil } } else { monitor.addLocalMonitor = { _, _ in nil } }
            monitor.watchesRealInput = true
            XCTAssertFalse(monitor.isWatchingRealInput)
            monitor.stop()
        }
    }

    private func firstSample(sinceOwn: (CGEventType) -> TimeInterval, read: (CGEventType) -> TimeInterval) -> TimeInterval {
        var counts = SystemInput.Counts()
        return counts.secondsSinceLast(now: 0, own: { (0, sinceOwn($0)) }, system: { (0, read($0)) })
    }

    /// The latest of a key, a click, a drag and a scroll. A move alone isn't asked about: a trembling hand is no input.
    func testMacOSIsAskedAboutEachKind() {
        XCTAssertEqual(Set(SystemInput.kinds.map(\.rawValue)), Set([CGEventType.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                                    .leftMouseUp, .rightMouseUp, .otherMouseUp,
                                                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel].map(\.rawValue)))
        for kind in SystemInput.kinds {
            XCTAssertEqual(firstSample(sinceOwn: { _ in 5000 }) { $0 == kind ? 1.5 : 900 }, 1.5, "\(kind.rawValue)")
        }
        XCTAssertEqual(firstSample(sinceOwn: { _ in 5000 }) { _ in 900 }, 900)
        // An answer that isn't a time is somebody.
        for strange in [-1, TimeInterval.nan] { XCTAssertEqual(firstSample(sinceOwn: { _ in 5000 }) { $0 == .keyDown ? strange : 900 }, 0) }
    }

    func testOwnScrollDoesNotHideAKeyBeforeOrAfterIt() {
        for key in [1.05, 0.95] {
            let age = firstSample(sinceOwn: { $0 == .scrollWheel ? 1 : .infinity }) {
                $0 == .keyDown ? key : ($0 == .scrollWheel ? 1 : .infinity)
            }
            XCTAssertEqual(age, key)
        }
    }

    /// Between two events of Hyperglide's own, a millisecond apart, a real key is still somebody.
    func testARealKeyBetweenOwnEventsCounts() throws {
        let monitor = fakeMonitor()
        var count = 0
        monitor.onRealInput = { count += 1 }
        monitor.watchesRealInput = true
        defer { monitor.stop() }
        for step in 0..<20 {
            monitor.noteRealInput(try event(.keyDown, at: 10 + Double(step) / 1000, tag: SyntheticInput.eventTag))
            monitor.noteRealInput(try event(.leftMouseDragged, move: (40, 0), at: 10 + Double(step) / 1000, from: Int64(getpid())))
        }
        XCTAssertEqual(count, 0)
        monitor.noteRealInput(try event(.keyDown, at: 10.0101))
        XCTAssertEqual(count, 1)
        monitor.noteRealInput(try event(.keyDown, at: 10.0102, tag: SyntheticInput.eventTag))
        XCTAssertEqual(count, 1)
    }

    /// With the monitors silent only the counts are left. An event of the user's own may stand right beside one of ours, and the
    /// last one of ours may hide it.
    func testARealEventBesideOurOwnOfTheSameKindCounts() {
        for kind in SystemInput.kinds {
            func look(_ events: String, lost: Int = 0) -> (soon: TimeInterval, later: TimeInterval) {
                var counts = SystemInput.Counts(), now = 100.0
                var own = (count: 5, at: 50.0), all = (count: 900, at: 50.0)
                func age() -> TimeInterval {
                    counts.secondsSinceLast(now: now, own: { $0 == kind ? (own.count, now - own.at) : (0, .infinity) },
                                            system: { $0 == kind ? (all.count, now - all.at) : (1, 5000) })
                }
                XCTAssertGreaterThanOrEqual(age(), 2)
                for event in events {
                    now += 0.05
                    if event == "o" { own = (own.count + 1, now) } else { XCTAssertEqual(event, "u") }
                    all = (all.count + 1, now)
                }
                all.count -= lost
                now += 0.05
                let soon = age()
                all.count += lost
                now += 0.25
                return (soon, age())
            }
            for events in ["u", "ou", "uo", "ouo", "oouoo"] {
                XCTAssertLessThan(look(events).soon, 1, "\(kind.rawValue) \(events)")
                XCTAssertLessThan(look(events).later, 1, "\(kind.rawValue) \(events): not forgotten at once")
            }
            for events in ["o", "ooooo"] {
                XCTAssertGreaterThanOrEqual(look(events).soon, 2, "\(kind.rawValue) \(events)")
                XCTAssertGreaterThanOrEqual(look(events).later, 2, "\(kind.rawValue) \(events)")
                // A surplus a full polling interval later can no longer be attributed to an earlier post.
                XCTAssertLessThan(look(events, lost: 1).later, 1, "\(kind.rawValue) \(events), too late")
            }
        }
    }

    func testDelayedCountsWhileTypingAndScrolling() {
        for kind in [CGEventType.keyDown, .scrollWheel] {
            for pending in [1, 3] {
                for user in [false, true] {
                    var counts = SystemInput.Counts(), now = 0.0
                    let scenario = "\(kind.rawValue), pending \(pending), user \(user)"
                    for step in 0...(user ? 12 : 13) {
                        now = Double(step) * 0.25
                        // Catch up during continued work for one late event and after work stops for three.
                        let lastStep = step == 13 && pending == 3 ? 12 : step
                        let lastPost = Double(lastStep) * 0.25 - 0.0005
                        let caughtUp = now + 0.003
                        let posted = lastStep * (kind == .keyDown ? 50 : 31)
                        let real = user && step == 12
                        let age = counts.secondsSinceLast(now: now, own: {
                            $0 == kind && step > 0 ? (posted, now - lastPost) : (0, .infinity)
                        }, system: {
                            guard $0 == kind, step > 0 else { return (0, .infinity) }
                            let missing = step <= 12 && now < caughtUp ? pending : 0
                            // The user's key just before ours can make the first counts look equal.
                            let last = lastPost - (missing == 0 ? 0 : 0.001)
                            return (posted - missing + (real ? 1 : 0), now - last)
                        }, wait: { now += $0 })
                        XCTAssertEqual(age < 2, real, "\(scenario), step \(step)")
                    }
                }
            }
        }
    }

    func testOneBoundedRetryForAllMissingCounts() {
        var counts = SystemInput.Counts(), now = 0.0
        var waits = [TimeInterval]()
        func sample(_ posted: Int, _ seen: Int) -> TimeInterval {
            counts.secondsSinceLast(now: now, own: { _ in (posted, 0.01) }, system: { _ in (seen, 0.01) },
                                    wait: { waits.append($0); now += $0 })
        }
        XCTAssertGreaterThanOrEqual(sample(0, 0), 2)
        XCTAssertGreaterThanOrEqual(sample(1, 1), 2)
        XCTAssertTrue(waits.isEmpty)
        XCTAssertGreaterThanOrEqual(sample(4, 1), 2)
        XCTAssertEqual(waits.count, 1)
        XCTAssertGreaterThanOrEqual(now, 0.003)
        XCTAssertLessThanOrEqual(now, 0.005)
        XCTAssertGreaterThanOrEqual(sample(4, 1), 2)
        XCTAssertEqual(waits.count, 1, "no debt at the next look")
    }

    func testRealKeyDuringScrollRetryIsSeenInTheSameSample() {
        var counts = SystemInput.Counts(), now = 0.0
        _ = counts.secondsSinceLast(now: now, own: { _ in (0, .infinity) }, system: { _ in (0, .infinity) })
        let age = counts.secondsSinceLast(now: now, own: { $0 == .scrollWheel ? (1, now) : (0, .infinity) },
                                        system: { kind in
            if now >= 0.003 && kind == .keyDown { return (1, now - 0.003) }
            if now >= 0.003 && kind == .scrollWheel { return (1, now) }
            return (0, .infinity)
        }, wait: { now += $0 })
        XCTAssertLessThan(age, 0.005)
    }

    func testContinuousTypingCannotRenewAMissingEvent() {
        for kind in [CGEventType.keyDown, .leftMouseDragged, .scrollWheel] {
            var counts = SystemInput.Counts()
            func sample(_ now: Double, _ own: Int, _ all: Int) -> TimeInterval {
                counts.secondsSinceLast(now: now, own: { $0 == kind && own > 0 ? (own, 0.01) : (0, .infinity) },
                                        system: { $0 == kind && all > 10 ? (all, 0.01) : (10, 5000) })
            }
            XCTAssertGreaterThanOrEqual(sample(0, 0, 10), 2)
            XCTAssertGreaterThanOrEqual(sample(0.25, 1, 10), 2)
            XCTAssertGreaterThanOrEqual(sample(0.5, 2, 11), 2)
            XCTAssertGreaterThanOrEqual(sample(1.5, 6, 15), 2)
            XCTAssertLessThan(sample(1.75, 7, 17), 1, "user just before ours, kind \(kind.rawValue)")
        }
    }

    func testAnAmbiguousCatchUpWhileTypingCountsAsInput() {
        var counts = SystemInput.Counts()
        func sample(_ now: Double, _ own: Int, _ all: Int) -> TimeInterval {
            counts.secondsSinceLast(now: now, own: { $0 == .keyDown && own > 0 ? (own, 0.01) : (0, .infinity) },
                                    system: { $0 == .keyDown && all > 10 ? (all, 0.01) : (10, 5000) })
        }
        _ = sample(0, 0, 10)
        _ = sample(0.25, 1, 10)
        XCTAssertLessThan(sample(0.5, 2, 12), 1)
    }

    func testANewKeyJustAfterAMissingPostIsNotALateCount() {
        var counts = SystemInput.Counts()
        func sample(_ now: Double, _ own: Int, _ all: Int, age: Double) -> TimeInterval {
            counts.secondsSinceLast(now: now, own: { $0 == .keyDown && own > 0 ? (own, now - 0.24) : (0, .infinity) },
                                    system: { $0 == .keyDown ? (all, age) : (0, .infinity) })
        }
        _ = sample(0, 0, 10, age: 100)
        _ = sample(0.25, 1, 10, age: 100)
        XCTAssertLessThan(sample(0.5, 1, 11, age: 0.24), 1)
    }

    /// A missing post is forgotten even if macOS never catches up.
    func testAnOwnEventThatNeverArrivesIsForgotten() {
        var counts = SystemInput.Counts(), now = 100.0
        var own = (count: 0, at: 0.0), all = (count: 10, at: 0.0)
        func age() -> TimeInterval {
            counts.secondsSinceLast(now: now, own: { $0 == .keyDown ? (own.count, now - own.at) : (0, .infinity) },
                                    system: { $0 == .keyDown ? (all.count, now - all.at) : (1, 5000) })
        }
        _ = age()
        own = (3, now)
        now += 0.5
        XCTAssertGreaterThanOrEqual(age(), 2)
        now += 1
        XCTAssertGreaterThanOrEqual(age(), 2)
        now += 0.1
        (own, all) = ((4, now + 0.05), (12, now + 0.05)) // The user's key, then ours.
        now += 0.1
        XCTAssertLessThan(age(), 1)
    }

    /// macOS counts what Hyperglide posts like any other event. The last one of ours isn't somebody, one after it is.
    func testHyperglidesOwnLastEventIsNotSomebody() {
        func seconds(_ key: TimeInterval, own: TimeInterval) -> TimeInterval { firstSample(sinceOwn: { _ in own }) { $0 == .keyDown ? key : 900 } }
        XCTAssertGreaterThan(seconds(1, own: 1), 2)
        XCTAssertGreaterThan(seconds(1.02, own: 1), 2, "it takes a moment to arrive")
        XCTAssertGreaterThan(seconds(0.98, own: 1), 2)
        XCTAssertEqual(seconds(0.5, own: 1), 0.5)
    }
}
