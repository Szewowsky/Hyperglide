import AppKit
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
final class OverlayDismissalTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "OverlayDismissalTests.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testDefaultsExpireAndMoveIndependentlyAndRespectExistingChoices() {
        let fresh = AppSettings(defaults: defaults)
        XCTAssertFalse(fresh.keepAnnotations)
        XCTAssertTrue(fresh.dismissOnMouseMove)
        fresh.keepAnnotations = true
        let previous = AppSettings(defaults: defaults)
        XCTAssertTrue(previous.keepAnnotations)
        XCTAssertTrue(previous.dismissOnMouseMove)
        previous.dismissOnMouseMove = false
        XCTAssertFalse(AppSettings(defaults: defaults).dismissOnMouseMove)
    }

    func testExpiryWithoutMovementAndCancellationWhenAnotherTaskStarts() async throws {
        let overlay = OverlayController(studioMode: GlideStudioMode(defaults: defaults), offscreen: true)
        let mark = makeBoxAnnotation(offset: .zero)
        overlay.showAnnotation(mark)
        overlay.setExpiry(enabled: true, after: .milliseconds(30))
        overlay.clearAnnotations()
        overlay.showAnnotation(mark)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)
        overlay.setExpiry(enabled: true, after: .milliseconds(30))
        overlay.setExpiry(enabled: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)
        overlay.setExpiry(enabled: true, after: .milliseconds(30))
        try await eventually { overlay.annotationCountForTesting == 0 }
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
    }

    func testDismissOnMouseMoveDefaultsToTrue() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode)
        XCTAssertTrue(overlay.dismissOnMouseMove)
    }

    func testManualMouseMoveDismissesAllAnnotationsAndCleansUpMonitors() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode)
        var pointer = ScreenGeometry.cocoaPoint(fromQuartz: OverlayDrawing.visibleFrame(near: .zero).center)
        overlay.mouseLocationForTesting = { pointer }

        overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
        overlay.showAnnotation(makeBoxAnnotation(offset: CGPoint(x: 120, y: 0)))
        XCTAssertEqual(overlay.annotationCountForTesting, 2)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)

        pointer = NSPoint(x: pointer.x + 20, y: pointer.y)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: pointer))

        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)
        XCTAssertFalse(overlay.hasActivePointerMonitorsForTesting)
        XCTAssertFalse(overlay.isDismissChipShownForTesting)
    }

    func testSmallJitterNearDrawingOriginDoesNotDismiss() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode)
        let origin = ScreenGeometry.cocoaPoint(fromQuartz: OverlayDrawing.visibleFrame(near: .zero).center)
        overlay.mouseLocationForTesting = { origin }

        overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        // Repeated small jitter within a few points of the starting position should be ignored.
        let jitters = [
            NSPoint(x: origin.x + 2, y: origin.y + 1),
            NSPoint(x: origin.x - 2, y: origin.y - 1),
            NSPoint(x: origin.x + 3, y: origin.y - 2),
            NSPoint(x: origin.x - 3, y: origin.y + 3),
            NSPoint(x: origin.x + 4, y: origin.y + 2),
        ]
        for point in jitters {
            overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: point))
            XCTAssertEqual(overlay.annotationCountForTesting, 1)
            XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)
        }

        // Intentional movement beyond the jitter threshold clears all annotations.
        let intentional = NSPoint(x: origin.x + 12, y: origin.y)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: intentional))
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)
    }

    func testSyntheticAgentMovesAreIgnoredAndFirstRealMoveAfterwardDismissesImmediately() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode)
        let start = NSPoint(x: 200, y: 200)
        overlay.mouseLocationForTesting = { start }

        overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        // Simulate an agent move (notification + stamped CGEvent) across the screen.
        let agentCocoaTarget = NSPoint(x: 620, y: 420)
        let agentQuartzTarget = ScreenGeometry.quartzPoint(fromCocoa: agentCocoaTarget)
        overlay.moveAgentCursor(to: agentQuartzTarget, duration: 0.5)
        overlay.handlePointerEventForTesting(try makeSyntheticMouseMoveEvent(atCocoa: agentCocoaTarget))

        XCTAssertEqual(overlay.annotationCountForTesting, 1, "Synthetic agent move must not dismiss annotations")
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)

        // Small jitter around the agent's new resting spot stays ignored.
        let smallJitterAfterAgent = NSPoint(x: agentCocoaTarget.x + 2, y: agentCocoaTarget.y - 2)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: smallJitterAfterAgent))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        // The very first real move after the agent move must dismiss immediately without a cooldown drop.
        let firstRealMove = NSPoint(x: agentCocoaTarget.x + 15, y: agentCocoaTarget.y)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: firstRealMove))
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)
    }

    func testMouseMoveDismissesInPresentationModeWhenEnabled() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        mode.isManual = true
        let overlay = OverlayController(studioMode: mode)
        let origin = NSPoint(x: 320, y: 320)
        overlay.mouseLocationForTesting = { origin }

        overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)
        XCTAssertFalse(overlay.isDismissChipShownForTesting)

        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: NSPoint(x: origin.x + 2, y: origin.y + 1)))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: NSPoint(x: origin.x + 18, y: origin.y)))
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)
        XCTAssertFalse(overlay.isDismissChipShownForTesting)
    }

    func testRedrawingAfterDismissalReArmsMouseMoveDismissal() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode)
        var pointer = NSPoint(x: 240, y: 240)
        overlay.mouseLocationForTesting = { pointer }

        overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)

        pointer = NSPoint(x: 270, y: 240)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: pointer))
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)

        // Draw again from the new cursor position; jitter stays, real movement clears again.
        overlay.showAnnotation(makeBoxAnnotation(offset: CGPoint(x: 40, y: 40)))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)

        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: NSPoint(x: pointer.x + 3, y: pointer.y)))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        pointer = NSPoint(x: pointer.x + 20, y: pointer.y)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: pointer))
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)
    }

    func testDisabledDismissOnMouseMoveKeepsHoverChipAndSuppressesPresentationMode() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode)
        overlay.dismissOnMouseMove = false

        let quartzCenter = OverlayDrawing.visibleFrame(near: .zero).center
        let cocoaCenter = ScreenGeometry.cocoaPoint(fromQuartz: quartzCenter)
        var pointer = NSPoint(x: 100, y: 100)
        overlay.mouseLocationForTesting = { pointer }

        let id = overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)

        // Moving across the screen does not dismiss annotations when disabled.
        pointer = NSPoint(x: 500, y: 500)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: pointer))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        // Resting over an annotation shows the original × dismiss chip after the dwell delay.
        pointer = cocoaCenter
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: pointer))
        try await eventually { overlay.isDismissChipShownForTesting }
        XCTAssertTrue(overlay.isDismissChipShownForTesting)

        // Presentation Mode hides × and suspends monitors when dismissOnMouseMove is false.
        mode.isManual = true
        XCTAssertFalse(overlay.isDismissChipShownForTesting)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)

        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: NSPoint(x: 50, y: 50)))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        // Returning to normal mode lets the user still remove manually by ID / ×.
        mode.isManual = false
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)
        overlay.removeAnnotation(id)
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)
    }

    func testTogglingDismissOnMouseMoveInFlight() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        let overlay = OverlayController(studioMode: mode)
        overlay.dismissOnMouseMove = false

        let quartzCenter = OverlayDrawing.visibleFrame(near: .zero).center
        var pointer = ScreenGeometry.cocoaPoint(fromQuartz: quartzCenter)
        overlay.mouseLocationForTesting = { pointer }

        overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: pointer))
        try await eventually { overlay.isDismissChipShownForTesting }
        XCTAssertTrue(overlay.isDismissChipShownForTesting)

        // Flip ON in flight: hides the × chip, keeps monitors active, and anchors at current cursor.
        overlay.dismissOnMouseMove = true
        XCTAssertFalse(overlay.isDismissChipShownForTesting)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)

        // Small jitter doesn't dismiss right after enabling.
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: NSPoint(x: pointer.x + 2, y: pointer.y - 2)))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        // Flip OFF in flight: large moves no longer dismiss.
        overlay.dismissOnMouseMove = false
        pointer = NSPoint(x: pointer.x + 40, y: pointer.y)
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: pointer))
        XCTAssertEqual(overlay.annotationCountForTesting, 1)

        // Flip ON again in flight: re-anchors at the new position, then real movement dismisses.
        overlay.dismissOnMouseMove = true
        overlay.handlePointerEventForTesting(try makeMouseMoveEvent(atCocoa: NSPoint(x: pointer.x + 20, y: pointer.y)))
        XCTAssertEqual(overlay.annotationCountForTesting, 0)
        XCTAssertEqual(overlay.pointerMonitorCountForTesting, 0)
    }

    func testDeinitDoesNotRetainOverlayController() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one display")
        let mode = GlideStudioMode(defaults: defaults)
        weak var weakOverlay: OverlayController?
        do {
            let overlay = OverlayController(studioMode: mode)
            weakOverlay = overlay
            overlay.showAnnotation(makeBoxAnnotation(offset: .zero))
            XCTAssertEqual(overlay.pointerMonitorCountForTesting, 2)
        }
        XCTAssertNil(weakOverlay)
    }

    // MARK: - Helpers

    private func makeBoxAnnotation(offset: CGPoint) -> ResolvedAnnotation {
        let center = OverlayDrawing.visibleFrame(near: .zero).center
        return ResolvedAnnotation(
            kind: .box,
            rect: CGRect(x: center.x - 40 + offset.x, y: center.y - 20 + offset.y, width: 80, height: 40),
            points: [],
            label: "Target",
            color: nil
        )
    }

    private func makeMouseMoveEvent(atCocoa point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: point,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ))
    }

    private func makeSyntheticMouseMoveEvent(atCocoa point: NSPoint) throws -> NSEvent {
        let quartz = ScreenGeometry.quartzPoint(fromCocoa: point)
        let cgEvent = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: quartz,
            mouseButton: .left
        ))
        cgEvent.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
    }
}
