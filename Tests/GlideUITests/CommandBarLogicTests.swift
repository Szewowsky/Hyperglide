import AppKit
import SwiftUI
import XCTest
import GlideCore
@testable import Glide

final class CommandBarAnchorTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 58, width: 1920, height: 992)

    func testFramesSitBelowTheTopAndAwayFromTheSides() {
        let size = CGSize(width: 220, height: 36)
        let leading = CommandBarAnchor.leading.frame(size: size, in: visible)
        let center = CommandBarAnchor.center.frame(size: size, in: visible)
        let trailing = CommandBarAnchor.trailing.frame(size: size, in: visible)
        for frame in [leading, center, trailing] {
            XCTAssertEqual(frame.maxY, visible.maxY - 8)
            XCTAssertEqual(frame.size, size)
        }
        XCTAssertEqual(leading.minX, 12)
        XCTAssertEqual(center.midX, visible.midX)
        XCTAssertEqual(trailing.maxX, visible.maxX - 12)
    }

    func testFramesOnASecondaryScreen() {
        let screen = CGRect(x: -1440, y: 0, width: 1440, height: 875)
        let frame = CommandBarAnchor.trailing.frame(size: CGSize(width: 520, height: 44), in: screen)
        XCTAssertEqual(frame.maxX, -12)
        XCTAssertEqual(frame.maxY, 867)
        XCTAssertEqual(frame.minY, 823)
    }

    func testSnapPicksTheThirdHoldingTheCenter() {
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 10, in: visible), .leading)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 639, in: visible), .leading)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 640, in: visible), .center)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 1279, in: visible), .center)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 1280, in: visible), .trailing)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 5000, in: visible), .trailing)
        let offset = CGRect(x: 1920, y: 0, width: 1200, height: 800)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 1920 + 100, in: offset), .leading)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 1920 + 600, in: offset), .center)
        XCTAssertEqual(CommandBarAnchor.nearest(midX: 1920 + 1100, in: offset), .trailing)
    }

    func testAlignmentFollowsTheAnchor() {
        XCTAssertEqual(CommandBarAnchor.leading.alignment, .topLeading)
        XCTAssertEqual(CommandBarAnchor.center.alignment, .top)
        XCTAssertEqual(CommandBarAnchor.trailing.alignment, .topTrailing)
        XCTAssertEqual(CommandBarAnchor(rawValue: "trailing"), .trailing)
    }
}

final class CommandBarSurfaceTests: XCTestCase {
    typealias Inputs = CommandBarSurface.Inputs

    func testRestingByDefault() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs()), .resting)
        XCTAssertEqual(CommandBarSurface.resting.width, 220)
        XCTAssertEqual(CommandBarSurface.typing.width, 520)
    }

    func testConfirmationWinsOverEverything() {
        let inputs = Inputs(confirming: true, listening: true, settling: true, busy: true, panelIsKey: true,
                            hasInput: true, newestIsError: true, messageCount: 5, hasOutcome: true)
        XCTAssertEqual(CommandBarSurface.resolve(inputs), .confirming)
    }

    func testListeningSteersWhileBusy() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(listening: true)), .listening)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(listening: true, busy: true)), .steering)
    }

    func testTranscribingBeforeBusy() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(settling: true, panelIsKey: true)), .transcribing)
    }

    func testBusyIsWorkingUnlessFocusedOrDrafting() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(busy: true)), .working)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(busy: true, panelIsKey: true)), .steering)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(busy: true, hasInput: true)), .steering)
        // An old error doesn't show while a new task runs.
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(busy: true, newestIsError: true)), .working)
    }

    func testErrorUntilDismissed() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(panelIsKey: true, newestIsError: true, messageCount: 3)), .error)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(panelIsKey: true, newestIsError: true, errorDismissed: true,
                                                        messageCount: 3)), .conversation)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(newestIsError: true, errorDismissed: true)), .resting)
    }

    func testFocusedIdleBar() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(panelIsKey: true, messageCount: 1)), .typing)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(panelIsKey: true, messageCount: 2)), .conversation)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(panelIsKey: true, messageCount: 2, hasOutcome: true)), .conversation)
    }

    func testFinishedThenDraft() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(messageCount: 2, hasOutcome: true)), .finished)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(hasInput: true)), .typing)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(hasInput: true, hasOutcome: true)), .finished)
    }
}

final class CommandBarTimingTests: XCTestCase {
    func testDoubleEscapeWithinOneSecondStops() {
        var arming = CommandBarEscapeArming()
        XCTAssertFalse(arming.press(at: 10))
        XCTAssertTrue(arming.isArmed(at: 10.5))
        XCTAssertTrue(arming.press(at: 10.9))
        XCTAssertFalse(arming.isArmed(at: 10.95))
    }

    func testSlowSecondPressRearms() {
        var arming = CommandBarEscapeArming()
        XCTAssertFalse(arming.press(at: 10))
        XCTAssertFalse(arming.isArmed(at: 11))
        XCTAssertFalse(arming.press(at: 11.2))
        XCTAssertTrue(arming.press(at: 11.7))
    }

    func testThreePressesStopOnceThenArmAgain() {
        var arming = CommandBarEscapeArming()
        XCTAssertFalse(arming.press(at: 1))
        XCTAssertTrue(arming.press(at: 1.2))
        XCTAssertFalse(arming.press(at: 1.4))
        arming.reset()
        XCTAssertFalse(arming.isArmed(at: 1.5))
    }

    func testEscapeDeclinesAConfirmationFirst() {
        var arming = CommandBarEscapeArming()
        let result = arming.handlePress(at: 1, confirming: true, busy: true, hasInput: true, showsError: false)
        XCTAssertEqual(result, CommandBarEscapeResult(declineConfirmation: true))
        XCTAssertFalse(arming.isArmed(at: 1.1))
    }

    func testEscapeWhileBusyArmsThenStopsWithoutHiding() {
        var arming = CommandBarEscapeArming()
        XCTAssertEqual(arming.handlePress(at: 1, confirming: false, busy: true, hasInput: true, showsError: false),
                       CommandBarEscapeResult(armStop: true, clearInput: true))
        XCTAssertEqual(arming.handlePress(at: 1.5, confirming: false, busy: true, hasInput: false, showsError: false),
                       CommandBarEscapeResult(stopTask: true))
    }

    /// The app's double-Escape monitor sees the second press first and stops the task: the bar's own copy
    /// of that press must not hide the bar (Stop keeps it open).
    func testSecondPressAfterTheTaskWasStoppedIsConsumed() {
        var arming = CommandBarEscapeArming()
        _ = arming.handlePress(at: 1, confirming: false, busy: true, hasInput: false, showsError: false)
        let result = arming.handlePress(at: 1.4, confirming: false, busy: false, hasInput: false, showsError: false)
        XCTAssertEqual(result, CommandBarEscapeResult(consumedByStop: true))
        // The next press is an ordinary one again.
        XCTAssertEqual(arming.handlePress(at: 1.6, confirming: false, busy: false, hasInput: false, showsError: false),
                       CommandBarEscapeResult(hide: true))
    }

    func testEscapeOnAnIdleBarClearsThenDismissesThenHides() {
        var arming = CommandBarEscapeArming()
        XCTAssertEqual(arming.handlePress(at: 1, confirming: false, busy: false, hasInput: true, showsError: true),
                       CommandBarEscapeResult(clearInput: true))
        // Idle presses never arm: a quick second press acts normally.
        XCTAssertEqual(arming.handlePress(at: 1.2, confirming: false, busy: false, hasInput: false, showsError: true),
                       CommandBarEscapeResult(dismissError: true))
        XCTAssertEqual(arming.handlePress(at: 1.4, confirming: false, busy: false, hasInput: false, showsError: false),
                       CommandBarEscapeResult(hide: true))
    }

    func testEscapeWhileBusyNeverHides() {
        var arming = CommandBarEscapeArming()
        let result = arming.handlePress(at: 1, confirming: false, busy: true, hasInput: false, showsError: false)
        XCTAssertEqual(result, CommandBarEscapeResult(armStop: true))
        XCTAssertFalse(result.hide)
    }

    func testCollapseDelay() {
        XCTAssertEqual(CommandBarTiming.collapseDelay(words: 0), 8)
        XCTAssertEqual(CommandBarTiming.collapseDelay(words: 28), 8)
        XCTAssertEqual(CommandBarTiming.collapseDelay(words: 70), 20, accuracy: 0.001)
        XCTAssertEqual(CommandBarTiming.collapseDelay(words: 500), 30)
        XCTAssertEqual(CommandBarTiming.wordCount("Sunny on  Saturday,\naround 24°C."), 5)
        XCTAssertEqual(CommandBarTiming.wordCount(nil), 0)
    }

    func testElapsedText() {
        XCTAssertEqual(CommandBarTiming.elapsedText(0), "0:00")
        XCTAssertEqual(CommandBarTiming.elapsedText(9.9), "0:09")
        XCTAssertEqual(CommandBarTiming.elapsedText(75), "1:15")
        XCTAssertEqual(CommandBarTiming.elapsedText(-3), "0:00")
    }

    func testWindowGrowsAtOnceAndShrinksLater() {
        let resting = CGSize(width: 220, height: 36)
        let typing = CGSize(width: 520, height: 44)
        let grow = CommandBarLayout.plan(current: resting, target: typing)
        XCTAssertEqual(grow.immediate, typing)
        XCTAssertFalse(grow.needsDeferred)

        let shrink = CommandBarLayout.plan(current: typing, target: resting)
        XCTAssertEqual(shrink.immediate, typing)
        XCTAssertTrue(shrink.needsDeferred)

        // Wider but shorter: grow the width now, keep the height until the content settles.
        let mixed = CommandBarLayout.plan(current: CGSize(width: 220, height: 120), target: CGSize(width: 520, height: 44))
        XCTAssertEqual(mixed.immediate, CGSize(width: 520, height: 120))
        XCTAssertTrue(mixed.needsDeferred)

        let same = CommandBarLayout.plan(current: typing, target: typing)
        XCTAssertEqual(same.immediate, typing)
        XCTAssertFalse(same.needsDeferred)
    }

    func testWaveformIsMirroredAndBounded() {
        let history: [CGFloat] = [1, 0.8, 0.6, 0.4, 0.3, 0.2, 0.1]
        let heights = CommandBarWaveform.heights(history: history)
        XCTAssertEqual(heights.count, 13)
        for index in 0..<6 { XCTAssertEqual(heights[index], heights[12 - index], accuracy: 0.0001) }
        XCTAssertEqual(heights[6], 20, accuracy: 0.0001)
        XCTAssertTrue(heights.allSatisfy { $0 >= 4 && $0 <= 20 })
        XCTAssertEqual(CommandBarWaveform.heights(history: Array(repeating: 0, count: 7)), Array(repeating: 4, count: 13))
        // Edge bars are damped: full level at the edge reaches only half the range.
        XCTAssertEqual(CommandBarWaveform.heights(history: Array(repeating: 1, count: 7))[0], 12, accuracy: 0.0001)
    }
}

@MainActor
final class CommandPanelModelTests: XCTestCase {
    override func setUp() {
        super.setUp()
        L10n.setSelection(.english)
    }

    override func tearDown() {
        L10n.setSelection(.system)
        super.tearDown()
    }

    func testElementIDsAreStrippedBeforeQuotedNames() {
        XCTAssertEqual(CommandPanelModel.strippingElementIDs("Click #12 “Send”"), "Click “Send”")
        XCTAssertEqual(CommandPanelModel.strippingElementIDs("Type #8 “See you at 6”"), "Type “See you at 6”")
        XCTAssertEqual(CommandPanelModel.strippingElementIDs("Press #3"), "Press #3")
        XCTAssertEqual(CommandPanelModel.strippingElementIDs("Scroll down"), "Scroll down")
    }

    func testRetryIgnoresSteers() {
        let model = CommandPanelModel(modelID: "haiku")
        model.resetConversation(instruction: "open Safari")
        model.append(.agent, "Opening Safari.")
        model.append(.user, "and search for the weather", isSteer: true)
        model.append(.error, "Something went wrong.")
        model.taskErrorID = model.messages.last?.id
        model.phase = .error("x")
        XCTAssertEqual(model.retryInstruction, "open Safari")
        XCTAssertEqual(model.surface, .error)
        XCTAssertEqual(model.headline.text, "Couldn't finish")
    }

    func testErrorWhileIdleHasNoRetry() {
        let model = CommandPanelModel(modelID: "haiku")
        model.append(.error, "The shortcut is taken.")
        XCTAssertNil(model.retryInstruction)
        XCTAssertEqual(model.surface, .error)
        XCTAssertEqual(model.headline.text, "Something needs attention")
        model.errorDismissed = true
        XCTAssertEqual(model.surface, .resting)
        // A new error shows again.
        model.append(.error, "Another one.")
        XCTAssertFalse(model.errorDismissed)
        XCTAssertEqual(model.surface, .error)
    }

    func testSurfaceFollowsState() {
        let model = CommandPanelModel(modelID: "haiku")
        XCTAssertEqual(model.surface, .resting)
        XCTAssertEqual(model.width, 220)
        XCTAssertFalse(model.sheetIsVisible)

        model.panelIsKey = true
        XCTAssertEqual(model.surface, .typing)
        model.setupHint = "Sign in"
        XCTAssertTrue(model.sheetIsVisible)
        model.setupHint = nil

        model.resetConversation(instruction: "open Messages")
        model.panelIsKey = false
        model.phase = .acting
        model.activity = "Click #4 “New Message”"
        XCTAssertEqual(model.surface, .working)
        XCTAssertEqual(model.width, 520)
        XCTAssertEqual(model.headline.text, "Click “New Message”")
        XCTAssertTrue(model.headline.emphasized)
        XCTAssertFalse(model.sheetIsVisible)

        model.append(.agent, "Writing to Alex now.")
        XCTAssertTrue(model.sheetIsVisible)
        XCTAssertEqual(model.latestReply?.text, "Writing to Alex now.")

        model.phase = .paused
        XCTAssertEqual(model.headline.text, "Paused while you use the mouse")
        XCTAssertFalse(model.headline.emphasized)

        model.panelIsKey = true
        model.phase = .acting
        XCTAssertEqual(model.surface, .steering)
        XCTAssertTrue(model.showsHistory)

        model.confirmation = "Send it?"
        XCTAssertEqual(model.surface, .confirming)
        XCTAssertEqual(model.headline.text, "Needs your OK")
        model.confirmation = nil

        model.panelIsKey = false
        model.phase = .idle
        model.outcome = .done
        XCTAssertEqual(model.surface, .finished)
        XCTAssertEqual(model.headline.text, "Hyperglide")
        model.outcome = .stopped
        XCTAssertEqual(model.headline.text, "Stopped")
        model.outcome = nil
        XCTAssertEqual(model.surface, .resting)
    }

    func testThinkingAndStartingHeadlines() {
        let model = CommandPanelModel(modelID: "haiku")
        model.phase = .starting
        XCTAssertEqual(model.headline.text, "Starting…")
        model.phase = .thinking
        XCTAssertEqual(model.headline.text, "Thinking…")
        XCTAssertFalse(model.headline.emphasized)
    }

    func testMeterHistoryKeepsSevenNewestFirst() {
        let meter = CommandPanelVoiceMeter()
        for level in [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8] as [Float] { meter.update(level) }
        XCTAssertEqual(meter.history.count, 7)
        XCTAssertEqual(meter.history.first ?? 0, 0.8, accuracy: 0.001)
        XCTAssertGreaterThan(meter.history[0], meter.history[6])
        meter.reset()
        XCTAssertEqual(meter.history, Array(repeating: 0, count: 7))
        XCTAssertEqual(meter.level, 0)
    }
}

@MainActor
final class OverlayHitTestTests: XCTestCase {
    private func plan(_ kind: Annotation.Kind, _ elements: [OverlayAnnotationPlan.Element], bounds: CGRect) -> OverlayAnnotationPlan {
        OverlayAnnotationPlan(kind: kind, elements: elements, color: Brand.accent, bounds: bounds)
    }

    func testBubblesByFrame() {
        let frame = CGRect(x: 100, y: 100, width: 200, height: 60)
        let note = plan(.note, [.bubble("Hi", frame: frame)], bounds: frame)
        XCTAssertTrue(OverlayDrawing.hitTest(note, CGPoint(x: 150, y: 130)))
        XCTAssertFalse(OverlayDrawing.hitTest(note, CGPoint(x: 99, y: 130)))
    }

    func testShapesByBoundsWithSlack() {
        let oval = CGRect(x: 100, y: 100, width: 100, height: 40)
        let circle = plan(.circle, [.stroke(CGPath(ellipseIn: oval, transform: nil), width: 3, drawOn: true)], bounds: oval)
        XCTAssertTrue(OverlayDrawing.hitTest(circle, CGPoint(x: 150, y: 120)))
        XCTAssertTrue(OverlayDrawing.hitTest(circle, CGPoint(x: 94, y: 96)))
        XCTAssertFalse(OverlayDrawing.hitTest(circle, CGPoint(x: 90, y: 120)))
    }

    func testArrowsAlongTheStroke() {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 100, y: 100))
        let arrow = plan(.arrow, [.stroke(path, width: 3, drawOn: true)], bounds: CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertTrue(OverlayDrawing.hitTest(arrow, CGPoint(x: 50, y: 52)))
        XCTAssertFalse(OverlayDrawing.hitTest(arrow, CGPoint(x: 90, y: 10)))
    }

    func testDismissAnchorStaysOnScreen() {
        let visible = CGRect(x: 0, y: 25, width: 1440, height: 850)
        let inside = plan(.note, [], bounds: CGRect(x: 200, y: 300, width: 100, height: 50))
        XCTAssertEqual(OverlayDrawing.dismissAnchor(for: inside, visibleFrame: visible), CGPoint(x: 202, y: 302))
        let corner = plan(.note, [], bounds: CGRect(x: -20, y: 0, width: 100, height: 50))
        XCTAssertEqual(OverlayDrawing.dismissAnchor(for: corner, visibleFrame: visible), CGPoint(x: 15, y: 40))
    }
}

@MainActor
final class CommandBarPerfFixesTests: XCTestCase {
    func testCommandTextCacheIsBoundedExcludesStreamingAndClearsOnReset() {
        CommandPanelCommandText.clearCache()
        XCTAssertEqual(CommandPanelCommandText.cachedCountForTesting, 0)

        // Streaming (default cached: false) must never populate the cache.
        _ = CommandPanelCommandText.attributed("częściowa odpowiedź `ls`", baseSize: 14)
        XCTAssertEqual(CommandPanelCommandText.cachedCountForTesting, 0)

        // Bounded at CommandPanelCommandText.cacheLimit (200).
        for i in 0..<(CommandPanelCommandText.cacheLimit + 25) {
            _ = CommandPanelCommandText.attributed("wiadomość \(i) `claude auth status`", baseSize: 14, cached: true)
        }
        XCTAssertEqual(CommandPanelCommandText.cachedCountForTesting, CommandPanelCommandText.cacheLimit)

        // resetConversation clears cached private text.
        let model = CommandPanelModel(modelID: "sonnet")
        model.resetConversation(instruction: nil)
        XCTAssertEqual(CommandPanelCommandText.cachedCountForTesting, 0)
    }

    func testFadingScrollEdgesRespondToOffsetContentHeightAndMaxHeight() {
        typealias Edges = CommandBarFadingScroll<EmptyView>.Edges
        // Non-overflowing content shows no fades.
        XCTAssertEqual(CommandBarFadingScroll<EmptyView>.edges(offset: 0, contentHeight: 200, maxHeight: 320), Edges(top: false, bottom: false))
        // Shrinking maxHeight past contentHeight immediately turns on the bottom fade.
        XCTAssertEqual(CommandBarFadingScroll<EmptyView>.edges(offset: 0, contentHeight: 200, maxHeight: 150), Edges(top: false, bottom: true))
        // Middle of scroll shows both fades.
        XCTAssertEqual(CommandBarFadingScroll<EmptyView>.edges(offset: -80, contentHeight: 400, maxHeight: 200), Edges(top: true, bottom: true))
        // Bottom of scroll shows only top fade.
        XCTAssertEqual(CommandBarFadingScroll<EmptyView>.edges(offset: -200, contentHeight: 400, maxHeight: 200), Edges(top: true, bottom: false))
        // Growing contentHeight while at bottom turns the bottom fade back on.
        XCTAssertEqual(CommandBarFadingScroll<EmptyView>.edges(offset: -200, contentHeight: 460, maxHeight: 200), Edges(top: true, bottom: true))
        // Growing maxHeight to fit content clears both fades.
        XCTAssertEqual(CommandBarFadingScroll<EmptyView>.edges(offset: 0, contentHeight: 200, maxHeight: 240), Edges(top: false, bottom: false))
    }

    func testStreamingShadowInvalidationIsThrottledAndFlushesOnEndAndSettle() async throws {
        var now: TimeInterval = 100.0
        let settings = AppSettings(defaults: nil)
        let keys = APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] })
        keys.usesKeychain = false
        let controller = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        controller.uptime = { now }
        var invalidations = 0
        controller.onShadowInvalidatedForTesting = { invalidations += 1 }
        controller.show()
        invalidations = 0
        now += 0.2

        // Start streaming a reply.
        controller.agentSaying("pierwsza linia")
        XCTAssertTrue(controller.model.isWritingReply)

        // First frame invalidates immediately.
        controller.applyFrameForTesting(NSRect(x: 0, y: 0, width: 520, height: 100))
        XCTAssertEqual(invalidations, 1)

        // Rapid frames within 100 ms are throttled.
        now += 0.02
        controller.applyFrameForTesting(NSRect(x: 0, y: 0, width: 520, height: 120))
        now += 0.02
        controller.applyFrameForTesting(NSRect(x: 0, y: 0, width: 520, height: 140))
        XCTAssertEqual(invalidations, 1, "rapid frames within 100 ms must coalesce shadow invalidation")

        // Ending the reply ALWAYS flushes one final invalidation immediately.
        controller.agentSaid("pierwsza linia\ndruga linia")
        XCTAssertFalse(controller.model.isWritingReply)
        XCTAssertEqual(invalidations, 2, "ending a streamed reply must always invalidate the shadow once more")

        // Start another streamed reply, throttle, then verify dropping preview (nil) also flushes.
        now += 0.01
        controller.agentSaying("szkic")
        controller.applyFrameForTesting(NSRect(x: 0, y: 0, width: 520, height: 150))
        XCTAssertEqual(invalidations, 2)
        controller.agentSaying(nil)
        XCTAssertFalse(controller.model.isWritingReply)
        XCTAssertEqual(invalidations, 3, "dropping a streamed reply must flush pending shadow invalidation")

        // Start another streamed reply, advance past 100 ms so one invalidation fires, throttle again,
        // then let layoutWindow()'s settle timer fire while still writing: it must ALWAYS invalidate once more.
        now += 0.2
        controller.agentSaying("długa odpowiedź")
        controller.applyFrameForTesting(NSRect(x: 0, y: 0, width: 520, height: 160))
        XCTAssertEqual(invalidations, 4)
        now += 0.02
        controller.applyFrameForTesting(NSRect(x: 0, y: 0, width: 520, height: 180))
        XCTAssertEqual(invalidations, 4)
        controller.layoutWindowForTesting()
        let settledBefore = invalidations
        try await Task.sleep(for: .milliseconds(480))
        XCTAssertGreaterThan(invalidations, settledBefore, "settled size must always invalidate shadow once more even while still writing")

        // Clean up.
        controller.hide()
        CommandPanelCommandText.clearCache()
    }
}
