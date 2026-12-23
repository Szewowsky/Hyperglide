import AppKit
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// What only a window on the real screen can show: which pixels take a click, the spring, a press on a SwiftUI button and
/// on selectable text. The orb appears for a few seconds without focus, so it runs only with `GLIDE_ORB_LIVE=1`. Events are
/// handed to the window; nothing is posted to the system.
@MainActor
final class OrbLiveTests: XCTestCase {
    private var mouse = CGPoint.zero
    private var toggles = 0

    private final class Bar: PanelDelegate {
        var stops = 0
        func panelSubmitted(_ text: String) {}
        func panelRequestedStop() { stops += 1 }
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    private func event(_ type: NSEvent.EventType, at point: CGPoint, in panel: NSPanel) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func takesClicks(_ panel: NSPanel, at point: CGPoint) -> Bool {
        NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == panel.windowNumber
    }

    func testOnTheRealScreen() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GLIDE_ORB_LIVE"] == "1", "shows a window; run by hand")
        _ = NSApplication.shared
        let suite = "OrbLiveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defer { InMemoryDefaults().removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let bar = CommandPanelController(settings: settings, offscreen: true, studioMode: GlideStudioMode(defaults: defaults))
        let delegate = Bar()
        bar.delegate = delegate
        let orb = OrbController(bar: bar, settings: settings, defaults: defaults, toggleBar: { [weak self] in self?.toggles += 1 }, openAppearance: {})
        orb.mouseLocation = { [weak self] in self?.mouse ?? .zero }
        orb.announce = { _ in }
        orb.reduceMotion = { false }
        orb.start()
        defer { orb.hide() }
        try await Task.sleep(for: .milliseconds(350))

        // Only the orb takes clicks, not its window.
        let home = orb.center, frame = orb.orbPanelForTesting.frame
        XCTAssertTrue(takesClicks(orb.orbPanelForTesting, at: home))
        XCTAssertFalse(takesClicks(orb.orbPanelForTesting, at: CGPoint(x: frame.minX + 6, y: frame.minY + 6)))
        XCTAssertFalse(orb.orbPanelForTesting.isKeyWindow)

        // The agent's click passes, then the orb takes clicks again and its margin still doesn't.
        UIAgentPointer.postWillMove(to: ScreenGeometry.quartzPoint(fromCocoa: home), duration: 0)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(takesClicks(orb.orbPanelForTesting, at: home))
        try await eventually { !orb.isLettingThrough }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(takesClicks(orb.orbPanelForTesting, at: home))
        XCTAssertFalse(takesClicks(orb.orbPanelForTesting, at: CGPoint(x: frame.minX + 6, y: frame.minY + 6)))

        // A drag ends with a spring that comes to rest.
        mouse = home
        orb.orbPanelForTesting.sendEvent(try event(.leftMouseDown, at: mouse, in: orb.orbPanelForTesting))
        for _ in 0..<8 {
            mouse.y -= 20
            mouse.x += 12
            orb.orbPanelForTesting.sendEvent(try event(.leftMouseDragged, at: mouse, in: orb.orbPanelForTesting))
            try await Task.sleep(for: .milliseconds(12))
        }
        orb.orbPanelForTesting.sendEvent(try event(.leftMouseUp, at: mouse, in: orb.orbPanelForTesting))
        XCTAssertTrue(orb.pendingWorkForTesting.contains("move"))
        try await eventually(within: .seconds(3)) { !orb.pendingWorkForTesting.contains("move") }
        XCTAssertFalse(orb.pendingWorkForTesting.contains("move"))
        XCTAssertEqual(toggles, 0)

        // The card takes the keyboard without activating the app, and gives it back.
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        orb.openCard()
        try await Task.sleep(for: .milliseconds(450))
        let card = orb.cardPanelForTesting
        XCTAssertTrue(card.isKeyWindow)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front, "the app in front stays in front")
        XCTAssertTrue(card.frame.contains(CGPoint(x: orb.center.x, y: orb.orbFrame.minY - 60)))
        XCTAssertTrue(takesClicks(card, at: CGPoint(x: orb.center.x, y: orb.orbFrame.minY - 60)))
        XCTAssertFalse(takesClicks(card, at: CGPoint(x: card.frame.midX, y: card.frame.minY + 4)))
        XCTAssertTrue(orb.stage.showsOpener)
        mouse = CGPoint(x: orb.center.x + orb.stage.body.reach + OrbPlacement.stopGap + OrbPlacement.openerDiameter / 2, y: orb.center.y)
        orb.orbPanelForTesting.sendEvent(try event(.leftMouseDown, at: mouse, in: orb.orbPanelForTesting))
        orb.orbPanelForTesting.sendEvent(try event(.leftMouseUp, at: mouse, in: orb.orbPanelForTesting))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(orb.isCardOpen)
        XCTAssertFalse(card.isVisible)
        XCTAssertEqual(orb.pendingWorkForTesting, [])

        // Stop is a real button in a window that is never key.
        bar.agentTaskStarted("Zadanie")
        bar.agentPhaseChanged(.acting)
        try await Task.sleep(for: .milliseconds(450))
        mouse = CGPoint(x: orb.center.x - orb.stage.body.reach - OrbPlacement.stopGap - OrbPlacement.stopDiameter / 2, y: orb.center.y)
        XCTAssertTrue(takesClicks(orb.orbPanelForTesting, at: mouse))
        orb.orbPanelForTesting.sendEvent(try event(.leftMouseDown, at: mouse, in: orb.orbPanelForTesting))
        orb.orbPanelForTesting.sendEvent(try event(.leftMouseUp, at: mouse, in: orb.orbPanelForTesting))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(delegate.stops, 1)

        // The bubble: its card takes clicks, the rest of its window doesn't; a click on the text opens the bar.
        bar.agentSaid("Gotowe. Faktura poszła do Anny, a kopia do Ciebie. W arkuszu dopisałem datę i numer, więc nic już nie trzeba robić.")
        bar.agentPhaseChanged(.idle)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(orb.isBubbleShown)
        let bubble = orb.bubblePanelForTesting
        XCTAssertGreaterThan(orb.bubbleFrame.height, 60)
        mouse = CGPoint(x: orb.bubbleFrame.minX + 60, y: orb.bubbleFrame.maxY - 22)
        XCTAssertTrue(takesClicks(bubble, at: mouse))
        XCTAssertFalse(takesClicks(bubble, at: CGPoint(x: orb.bubbleFrame.midX, y: orb.bubbleFrame.minY - 30)))
        XCTAssertFalse(takesClicks(bubble, at: CGPoint(x: orb.bubbleFrame.minX - 8, y: orb.bubbleFrame.midY)))
        // Text may follow the mouse in a loop of its own until the release, so that one waits in the queue.
        NSApp.postEvent(try event(.leftMouseUp, at: mouse, in: bubble), atStart: false)
        bubble.sendEvent(try event(.leftMouseDown, at: mouse, in: bubble))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { bubble.sendEvent(up) }
        XCTAssertEqual(toggles, 1)
        XCTAssertFalse(bubble.isKeyWindow)
    }
}
