import AppKit
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// The orb with the real, offscreen command bar on isolated settings. No window of these tests appears on the desktop.
@MainActor
final class OrbControllerTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var studio: GlideStudioMode!
    private var bar: CommandPanelController!
    private var orb: OrbController!
    private var delegate: Bar!
    private var mouse = CGPoint.zero
    private var toggles = 0
    private var lookOpened = 0
    private var skillsOpened = 0
    private var said: [String] = []
    /// Waits asked for; they end only when the test says so.
    private var waits: [(time: TimeInterval, end: CheckedContinuation<Void, Never>)] = []

    private let laptop = OrbScreen(id: "laptop", frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                   visible: CGRect(x: 0, y: 60, width: 1512, height: 889), notch: 664...848, notchHeight: 32)
    private let monitor = OrbScreen(id: "monitor", frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
                                    visible: CGRect(x: 1512, y: 0, width: 2560, height: 1415))

    private final class Bar: PanelDelegate {
        var stops = 0, cancelledVoice = 0
        func panelSubmitted(_ text: String) {}
        func panelRequestedStop() { stops += 1 }
        func panelToggledVoice() {}
        func panelCancelledVoice() { cancelledVoice += 1 }
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    override func setUp() async throws {
        try await super.setUp()
        suite = "OrbControllerTests.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)
        usePolishInterface()
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        studio = GlideStudioMode(defaults: defaults)
        bar = CommandPanelController(settings: settings, offscreen: true, studioMode: studio)
        delegate = Bar()
        bar.delegate = delegate
        orb = make()
        orb.start()
    }

    override func tearDown() async throws {
        for wait in waits { wait.end.resume() }
        waits = []
        orb = nil
        bar = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func make(screens: [OrbScreen]? = nil) -> OrbController {
        let connected = screens ?? [laptop, monitor]
        let orb = OrbController(bar: bar, settings: settings, defaults: defaults, offscreen: true, screens: { connected },
                                toggleBar: { [weak self] in
                                    self?.toggles += 1
                                    self?.bar.toggle()
                                }, openAppearance: { [weak self] in self?.lookOpened += 1 },
                                openSkills: { [weak self] in self?.skillsOpened += 1 })
        orb.mouseLocation = { [weak self] in self?.mouse ?? .zero }
        orb.announce = { [weak self] in self?.said.append($0) }
        orb.reduceMotion = { false }
        orb.sleep = { [weak self] time in
            await withCheckedContinuation { end in
                guard let self else { return end.resume() }
                self.waits.append((time, end))
            }
            try Task.checkCancellation()
        }
        return orb
    }

    private func settle() async {
        for _ in 0..<4 { try? await Task.sleep(for: .milliseconds(8)) }
    }

    private func send(_ type: NSEvent.EventType, at point: CGPoint, clicks: Int = 1, time: TimeInterval = 0, to panel: OrbPanel? = nil,
                      synthetic: Bool = false) throws {
        mouse = point
        let window = panel ?? orb.orbPanelForTesting
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [], timestamp: time,
                                                     windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
        guard synthetic else { return window.sendEvent(event) }
        let types: [NSEvent.EventType: CGEventType] = [.leftMouseDown: .leftMouseDown, .leftMouseUp: .leftMouseUp, .leftMouseDragged: .leftMouseDragged]
        let made = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: XCTUnwrap(types[type]),
                                         mouseCursorPosition: ScreenGeometry.quartzPoint(fromCocoa: point), mouseButton: .left))
        made.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        window.sendEvent(try XCTUnwrap(NSEvent(cgEvent: made)))
    }

    private func click(at point: CGPoint, clicks: Int = 1) throws {
        try send(.leftMouseDown, at: point, clicks: clicks)
        try send(.leftMouseUp, at: point, clicks: clicks)
    }

    private func answer(_ text: String, task: String = "Zadanie") {
        bar.agentTaskStarted(task)
        bar.agentPhaseChanged(.thinking)
        bar.agentSaid(text)
        bar.agentPhaseChanged(.idle)
    }

    // MARK: Window

    func testTheWindowsNeverTakeFocusAndNeverShowInACapture() {
        for panel in [orb.orbPanelForTesting, orb.bubblePanelForTesting, orb.cardPanelForTesting] {
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertEqual(panel.collectionBehavior, [.canJoinAllSpaces, .fullScreenAuxiliary])
            XCTAssertEqual(panel.level, .statusBar)
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertEqual(panel.sharingType, .none)
        }
        studio.isManual = true
        studio.isRecording = true
        studio.showCommandBarInCapture = true
        orb.refresh()
        XCTAssertEqual(bar.panelSharingTypeForTesting, .readOnly, "the bar may be shown, the orb never")
        XCTAssertEqual(orb.orbPanelForTesting.sharingType, .none)
        XCTAssertEqual(orb.bubblePanelForTesting.sharingType, .none)
        orb.openCard()
        XCTAssertEqual(orb.cardPanelForTesting.sharingType, .none)
    }

    func testNothingIsThereBeforeSetupIsFinished() async {
        let later = make()
        XCTAssertFalse(later.isOn)
        XCTAssertFalse(later.isOrbOnScreen)
        XCTAssertEqual(later.pendingWorkForTesting, [])
    }

    func testTheSettingTurnsItOnAndOffAtOnce() {
        XCTAssertTrue(orb.isOrbOnScreen)
        orb.hide()
        XCTAssertFalse(settings.appearance.showsOrb)
        XCTAssertFalse(orb.isOrbOnScreen)
        XCTAssertNil(bar.orbFrame())
        XCTAssertFalse(bar.showsReplyElsewhere())
        settings.appearance.showsOrb = true
        XCTAssertTrue(orb.isOrbOnScreen)
    }

    // MARK: Click, drag, place

    func testAClickDoesWhatTheShortcutDoesAndKeepsTheDraft() async throws {
        bar.model.input = "szkic"
        try click(at: orb.center)
        XCTAssertEqual(toggles, 1)
        XCTAssertTrue(bar.isVisible)
        XCTAssertEqual(bar.model.input, "szkic")
        try click(at: orb.center)
        XCTAssertFalse(bar.isVisible)
        XCTAssertEqual(bar.model.input, "szkic")
    }

    func testAClickBesideTheOrbIsNotOnIt() throws {
        try click(at: CGPoint(x: orb.center.x + 40, y: orb.center.y - 20))
        XCTAssertEqual(toggles, 0)
    }

    func testADragMovesItBetweenMonitorsAndIsRememberedAfterARestart() async throws {
        let start = orb.center
        try send(.leftMouseDown, at: start, time: 1)
        try send(.leftMouseDragged, at: CGPoint(x: 1000, y: 500), time: 1.1)
        try send(.leftMouseDragged, at: CGPoint(x: 2500, y: 700), time: 1.2)
        XCTAssertTrue(orb.isDragging)
        try send(.leftMouseDragged, at: CGPoint(x: 2500, y: 700), time: 1.4)
        try send(.leftMouseDragged, at: CGPoint(x: 2500, y: 700), time: 1.5)
        try send(.leftMouseDragged, at: CGPoint(x: 2500, y: 700), time: 1.6)
        try send(.leftMouseDragged, at: CGPoint(x: 2500, y: 700), time: 1.7)
        try send(.leftMouseUp, at: CGPoint(x: 2500, y: 700), time: 1.8)
        XCTAssertEqual(toggles, 0, "a drag is not a click")
        XCTAssertEqual(orb.center.x, 2500, accuracy: 0.5)
        XCTAssertEqual(orb.center.y, 700, accuracy: 0.5)

        let again = make()
        again.start()
        XCTAssertEqual(again.center.x, 2500, accuracy: 0.5)

        let unplugged = make(screens: [laptop])
        unplugged.start()
        XCTAssertEqual(unplugged.center, OrbPlacement.home(OrbBody(size: 44), on: laptop))
    }

    func testADoubleClickGoesHomeWithoutLeavingTheBarOpen() throws {
        try send(.leftMouseDown, at: orb.center, time: 1)
        try send(.leftMouseDragged, at: CGPoint(x: 400, y: 400), time: 1.1)
        for step in 2...6 { try send(.leftMouseDragged, at: CGPoint(x: 400, y: 400), time: 1 + Double(step) / 10) }
        try send(.leftMouseUp, at: CGPoint(x: 400, y: 400), time: 2)
        XCTAssertEqual(orb.center.x, 400, accuracy: 0.5)
        let place = orb.center
        try click(at: place)
        try click(at: place, clicks: 2)
        XCTAssertEqual(orb.center, OrbPlacement.home(OrbBody(size: 44), on: laptop))
        XCTAssertFalse(bar.isVisible)
    }

    func testTheMenu() {
        let menu = orb.makeMenu()
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["Model i effort…", "Pokaż pasek", "Skille", "Włącz czuwanie", "Wróć na miejsce", "Wygląd…", "Ukryj kulkę"])
        XCTAssertEqual(CaptureMenuVisibility.shared.forcedSharingType(for: menu), NSWindow.SharingType.none)
        menu.performActionForItem(at: 2)
        XCTAssertEqual(skillsOpened, 1)
        menu.performActionForItem(at: 6)
        XCTAssertEqual(lookOpened, 1)
        menu.performActionForItem(at: 1)
        XCTAssertTrue(bar.isVisible)
        menu.performActionForItem(at: 7)
        XCTAssertFalse(settings.appearance.showsOrb)
    }

    // MARK: Agent

    func testTheAgentsOwnClicksPressNothing() async throws {
        try send(.leftMouseDown, at: orb.center, synthetic: true)
        try send(.leftMouseDragged, at: CGPoint(x: 300, y: 300), synthetic: true)
        try send(.leftMouseUp, at: orb.center, synthetic: true)
        XCTAssertEqual(toggles, 0)
        XCTAssertEqual(orb.center, OrbPlacement.home(OrbBody(size: 44), on: laptop))

        answer("Gotowe.")
        await settle()
        XCTAssertTrue(orb.isBubbleShown)
        let text = CGPoint(x: orb.bubbleFrame.midX, y: orb.bubbleFrame.maxY - 6)
        try send(.leftMouseDown, at: text, to: orb.bubblePanelForTesting, synthetic: true)
        try send(.leftMouseUp, at: text, to: orb.bubblePanelForTesting, synthetic: true)
        XCTAssertEqual(toggles, 0)
        XCTAssertEqual(delegate.stops, 0)
    }

    func testTheAgentsPointerGoesThroughToTheAppBelowAndTheOrbTakesClicksAgain() async throws {
        UIAgentPointer.postWillMove(to: CGPoint(x: 5, y: 5), duration: 0)
        XCTAssertFalse(orb.isLettingThrough)
        let before = orb.orbPanelForTesting
        UIAgentPointer.postWillMove(to: ScreenGeometry.quartzPoint(fromCocoa: orb.center), duration: 0)
        XCTAssertTrue(orb.isLettingThrough)
        XCTAssertTrue(before.ignoresMouseEvents)
        try await eventually { !self.orb.isLettingThrough }
        // A fresh window: one that ever set `ignoresMouseEvents` takes clicks on its empty margin too.
        XCTAssertFalse(orb.orbPanelForTesting === before)
        XCTAssertFalse(orb.orbPanelForTesting.ignoresMouseEvents)
        XCTAssertEqual(orb.orbPanelForTesting.sharingType, .none)
        try click(at: orb.center)
        XCTAssertEqual(toggles, 1)
    }

    // MARK: Stop

    func testStopIsTheBarsOwnStopAndEndsListening() async {
        XCTAssertFalse(orb.stage.showsStop)
        bar.agentTaskStarted("Zadanie")
        bar.agentPhaseChanged(.acting)
        await settle()
        XCTAssertTrue(orb.stage.showsStop)
        orb.stage.onStop()
        XCTAssertEqual(delegate.stops, 1)
        XCTAssertEqual(delegate.cancelledVoice, 0)

        bar.agentPhaseChanged(.idle)
        bar.setListening(true)
        await settle()
        XCTAssertTrue(orb.stage.showsStop)
        orb.stage.onStop()
        XCTAssertEqual(delegate.stops, 2)
        XCTAssertEqual(delegate.cancelledVoice, 1)
    }

    func testAConsentStaysInTheBarAndStopSaysNo() async throws {
        let question = Task { @MainActor in await self.bar.agentConfirm("Wysłać?") }
        try await eventually { self.bar.model.confirmation != nil }
        await settle()
        XCTAssertEqual(orb.stage.state, .asking)
        XCTAssertTrue(bar.isVisible)
        orb.press()
        XCTAssertTrue(bar.isVisible, "the orb never hides a waiting question")
        XCTAssertNotNil(bar.model.confirmation)
        orb.stop()
        let approved = await question.value
        XCTAssertFalse(approved)
    }

    // MARK: State

    func testTheLoudnessReachesTheOrbOnlyWhileListening() async {
        bar.show()
        await settle()
        XCTAssertFalse(orb.pendingWorkForTesting.contains("level"))
        bar.setListening(true)
        await settle()
        bar.setVoiceLevel(0.8)
        guard case .listening(let level) = orb.stage.state else { return XCTFail("\(orb.stage.state)") }
        XCTAssertGreaterThan(level, 0.5)
        bar.setListening(false)
        await settle()
        XCTAssertFalse(orb.pendingWorkForTesting.contains("level"))
        XCTAssertEqual(orb.stage.state, .idle)
    }

    func testDoneShowsForAMomentThenNothingIsScheduled() async throws {
        answer("Gotowe.")
        await settle()
        XCTAssertEqual(orb.stage.state, .done)
        XCTAssertEqual(waits.map(\.time).sorted(), [OrbController.doneTime, OrbController.readingTime("Gotowe.")])
        while let wait = waits.popLast() { wait.end.resume() }
        await settle()
        XCTAssertEqual(orb.stage.state, .idle)
        XCTAssertNil(orb.stage.label)
        XCTAssertFalse(orb.isBubbleShown)
        XCTAssertEqual(orb.pendingWorkForTesting, [])
    }

    func testRestingSchedulesNothing() async {
        await settle()
        XCTAssertEqual(orb.stage.state, .idle)
        XCTAssertNil(orb.stage.label)
        XCTAssertFalse(orb.stage.showsStop)
        XCTAssertEqual(orb.pendingWorkForTesting, [])
        XCTAssertEqual(waits.count, 0)
    }

    func testTheLabelSaysWhatHappensUnlessTheBarDoes() async {
        bar.agentTaskStarted("Zadanie")
        bar.agentPhaseChanged(.thinking)
        await settle()
        XCTAssertEqual(orb.stage.label?.text, "Myślę")
        bar.show()
        await settle()
        XCTAssertNil(orb.stage.label)
        bar.hide()
        await settle()
        XCTAssertEqual(orb.stage.label?.text, "Myślę")
        XCTAssertEqual(said, ["Myślę"], "said once")
    }

    // MARK: Bubble

    func testAnAnswerIsNeverInTheBarAndInTheBubble() async {
        answer("Pierwsza odpowiedź.")
        await settle()
        XCTAssertFalse(bar.isVisible, "the bubble has it, so the bar stays away")
        XCTAssertTrue(orb.isBubbleShown)
        XCTAssertEqual(orb.bubble.text, "Pierwsza odpowiedź.")

        orb.press()
        await settle()
        XCTAssertTrue(bar.isVisible)
        XCTAssertFalse(orb.isBubbleShown)
        orb.press()
        await settle()
        XCTAssertFalse(bar.isVisible)
        XCTAssertFalse(orb.isBubbleShown, "already read in the bar")

        bar.show()
        answer("Druga odpowiedź.")
        await settle()
        XCTAssertFalse(orb.isBubbleShown)
    }

    func testWithoutTheOrbTheBarComesBackWithTheAnswerAsBefore() async {
        orb.hide()
        answer("Odpowiedź.")
        await settle()
        XCTAssertTrue(bar.isVisible)
        XCTAssertFalse(orb.isBubbleShown)
    }

    func testAnAnswerBeingWrittenStaysWhereItIsAndIsReadOnce() async {
        bar.agentTaskStarted("Zadanie")
        bar.agentPhaseChanged(.thinking)
        bar.agentSaying("Sprawdzam")
        await settle()
        XCTAssertEqual(orb.stage.state, .answering)
        XCTAssertTrue(orb.isBubbleShown)
        let left = orb.bubbleFrame.minX, top = orb.bubblePanelForTesting.frame.maxY
        for text in ["Sprawdzam Twoje", "Sprawdzam Twoje pliki i widzę, że trzy z nich zmieniły się od wczoraj, więc zostawiam je"] {
            bar.agentSaying(text)
            await settle()
            XCTAssertEqual(orb.bubble.text, text)
            XCTAssertEqual(orb.bubbleFrame.minX, left)
            XCTAssertEqual(orb.bubblePanelForTesting.frame.maxY, top)
        }
        XCTAssertFalse(orb.pendingWorkForTesting.contains("reading"))
        bar.agentSaid("Sprawdzam Twoje pliki. Gotowe.")
        bar.agentPhaseChanged(.idle)
        await settle()
        XCTAssertEqual(said.filter { $0.contains("Sprawdzam") }, ["Sprawdzam Twoje pliki. Gotowe."])
        XCTAssertTrue(orb.pendingWorkForTesting.contains("reading"))
    }

    func testClosedWhileWrittenItStaysClosed() async {
        bar.agentTaskStarted("Zadanie")
        bar.agentPhaseChanged(.thinking)
        bar.agentSaying("Długa")
        await settle()
        orb.bubble.onClose()
        XCTAssertFalse(orb.isBubbleShown)
        bar.agentSaying("Długa odpowiedź")
        await settle()
        bar.agentSaid("Długa odpowiedź do końca.")
        await settle()
        XCTAssertFalse(orb.isBubbleShown)
    }

    func testReadingWaitsForThePointerAndThePin() async {
        answer("Gotowe.")
        await settle()
        XCTAssertTrue(orb.pendingWorkForTesting.contains("reading"))
        orb.bubbleHovered(true)
        XCTAssertFalse(orb.pendingWorkForTesting.contains("reading"))
        orb.bubbleHovered(false)
        XCTAssertTrue(orb.pendingWorkForTesting.contains("reading"))
        orb.bubble.onPin()
        XCTAssertTrue(orb.bubble.isPinned)
        XCTAssertFalse(orb.pendingWorkForTesting.contains("reading"))

        // Pinned, it comes back after the bar goes.
        orb.press()
        await settle()
        XCTAssertFalse(orb.isBubbleShown)
        orb.press()
        await settle()
        XCTAssertTrue(orb.isBubbleShown)
        orb.bubble.onClose()
        await settle()
        XCTAssertFalse(orb.isBubbleShown)
        XCTAssertFalse(orb.bubble.isPinned)
    }

    func testReadingTimeGrowsWithTheAnswer() {
        XCTAssertEqual(OrbController.readingTime(""), 6)
        XCTAssertEqual(OrbController.readingTime(String(repeating: "a", count: 100)), 10, accuracy: 0.001)
        XCTAssertEqual(OrbController.readingTime(String(repeating: "a", count: 9000)), 60)
    }

    // MARK: Model card

    func testTheOpenerShowsOnHoverAndTogglesTheCard() async {
        XCTAssertFalse(orb.stage.showsOpener)
        orb.stage.onOpenCard()
        XCTAssertTrue(orb.isCardOpen)
        XCTAssertTrue(orb.stage.showsOpener)
        XCTAssertTrue(orb.cardPanelForTesting.canBecomeKey, "Esc and the arrows work in the card")
        XCTAssertFalse(orb.cardPanelForTesting.canBecomeMain)
        XCTAssertFalse(orb.cardPanelForTesting.isMovableByWindowBackground)
        orb.stage.onOpenCard()
        XCTAssertFalse(orb.isCardOpen)
        XCTAssertFalse(orb.stage.showsOpener)
        XCTAssertFalse(orb.cardPanelForTesting.canBecomeKey)
        await settle()
        XCTAssertEqual(orb.pendingWorkForTesting, [])
    }

    func testTheCardClosesOnEscOnTheOrbAndWhenTheBarOpens() async throws {
        orb.openCard()
        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                 characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        orb.cardPanelForTesting.sendEvent(esc)
        XCTAssertFalse(orb.isCardOpen)

        orb.openCard()
        try send(.leftMouseDown, at: orb.center)
        XCTAssertFalse(orb.isCardOpen)
        try send(.leftMouseUp, at: orb.center)
        XCTAssertTrue(bar.isVisible)

        orb.openCard()
        XCTAssertTrue(orb.isCardOpen)
        XCTAssertFalse(bar.isVisible, "one of them at a time")
        bar.show()
        XCTAssertFalse(orb.isCardOpen)
        orb.openCard()
        orb.hide()
        XCTAssertFalse(orb.isCardOpen)
    }

    func testTheCardNeverHasTheKeyboardWhileATaskRuns() async {
        orb.openCard()
        bar.agentTaskStarted("Zadanie")
        bar.agentPhaseChanged(.acting)
        await settle()
        XCTAssertFalse(orb.isCardOpen)
        orb.openCard()
        XCTAssertTrue(orb.isCardOpen, "it says why the model can't change now")
        XCTAssertFalse(orb.cardPanelForTesting.canBecomeKey)
        await settle()
        XCTAssertTrue(orb.isCardOpen)
    }

    func testTheCardNeverDeclinesAQuestionOrEndsListening() async throws {
        let question = Task { @MainActor in await self.bar.agentConfirm("Wysłać?") }
        try await eventually { self.bar.model.confirmation != nil }
        orb.openCard()
        XCTAssertFalse(orb.isCardOpen)
        XCTAssertNotNil(bar.model.confirmation)
        orb.stop()
        _ = await question.value
        bar.setListening(true)
        orb.openCard()
        XCTAssertFalse(orb.isCardOpen)
        XCTAssertEqual(delegate.cancelledVoice, 0)
    }

    func testTheBubbleStepsAsideForTheCard() async {
        answer("Gotowe.")
        await settle()
        XCTAssertTrue(orb.isBubbleShown)
        orb.openCard()
        XCTAssertFalse(orb.isBubbleShown)
        orb.closeCard()
        await settle()
        XCTAssertTrue(orb.isBubbleShown)
    }

    func testTheAgentsClicksPassThroughTheCard() throws {
        orb.openCard()
        let frame = orb.cardPanelForTesting.frame
        let point = CGPoint(x: frame.midX, y: frame.maxY - 90)
        try send(.leftMouseDown, at: point, to: orb.cardPanelForTesting, synthetic: true)
        XCTAssertTrue(orb.isCardOpen)
        UIAgentPointer.postWillMove(to: ScreenGeometry.quartzPoint(fromCocoa: point), duration: 0)
        XCTAssertTrue(orb.cardPanelForTesting.ignoresMouseEvents)
    }

    func testAnAnswerClosesTheCardThatWouldHideIt() async {
        bar.agentTaskStarted("Sprawdź arkusz")
        bar.agentPhaseChanged(.thinking)
        orb.openCard()
        XCTAssertTrue(orb.isCardOpen)
        bar.agentSaid("Gotowe.")
        bar.agentPhaseChanged(.idle)
        for _ in 0..<5 { await Task.yield(); orb.refresh() }
        XCTAssertFalse(orb.isCardOpen)
        XCTAssertTrue(orb.isBubbleShown)
    }

    func testAPinnedAnswerGoesWithItsConversation() async {
        bar.agentTaskStarted("Sprawdź arkusz")
        bar.agentSaid("Saldo to 1200 zł.")
        bar.agentPhaseChanged(.idle)
        bar.hide()
        orb.refresh()
        XCTAssertTrue(orb.isBubbleShown)
        orb.bubble.onPin()
        bar.connectionChanged(unsent: nil)
        orb.refresh()
        XCTAssertFalse(orb.isBubbleShown)
        XCTAssertFalse(orb.bubble.isPinned)
        XCTAssertEqual(orb.bubble.text, "")
    }

    func testAWholeActionOfTheAgentGoesThroughAndLeavesAFreshWindow() {
        let surface = OrbSurface(content: NSView(), size: CGSize(width: 40, height: 40), offscreen: true)
        surface.show(fade: 0)
        let first = surface.panel
        surface.hold()
        surface.hold()
        surface.release()
        XCTAssertTrue(first.ignoresMouseEvents)
        XCTAssertTrue(surface.panel === first)
        // Hidden and back in the middle of the action: the rest of it still goes through.
        surface.hide(fade: 0)
        surface.show(fade: 0)
        XCTAssertTrue(surface.panel.ignoresMouseEvents)
        surface.release()
        XCTAssertFalse(surface.isLettingThrough)
        XCTAssertFalse(surface.panel === first, "a window that once ignored the mouse would keep taking clicks on its empty pixels")
        XCTAssertFalse(surface.panel.ignoresMouseEvents)
        XCTAssertEqual(surface.panel.sharingType, .none)
        XCTAssertTrue(surface.panel.surface === surface)
    }

    func testTheBallGivesALittleWithTheHand() {
        XCTAssertEqual(OrbStage.stretch(for: CGVector(dx: 20, dy: 0)), .zero, "a slow hand moves a round ball")
        let fast = OrbStage.stretch(for: CGVector(dx: 9_000, dy: 0)), up = OrbStage.stretch(for: CGVector(dx: 0, dy: 800))
        XCTAssertLessThanOrEqual(fast.dx, OrbStage.mostStretch)
        XCTAssertGreaterThan(fast.dx, OrbStage.mostStretch * 0.95)
        XCTAssertEqual(up.dx, 0, accuracy: 0.001)
        XCTAssertGreaterThan(up.dy, 0.03)
    }

    func testARequestRemembersItsModelAndLevel() {
        bar.model.modelID = "sonnet"
        bar.model.effort = "high"
        orb.willSubmit()
        XCTAssertEqual(RecentModelPairs(defaults: defaults).pairs.first, ModelPair(modelID: "sonnet", effort: "high"))
    }

    func testTheAppNotesThePairRightBeforeItSubmits() throws {
        // `AppDelegate` can't be built in a test: the call is checked in its source.
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Glide/App/AppDelegate.swift")
        let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let submits = lines.indices.filter { lines[$0].hasPrefix("agent.submit(") }
        XCTAssertEqual(submits.count, 1)
        for index in submits { XCTAssertEqual(lines[index - 1], "orb?.willSubmit()") }
    }

    // MARK: Menu bar

    func testTheMenuBarKeepsStopTheMicrophoneAndTheOrbSwitch() throws {
        let status = StatusItemController(settings: settings, hotKeyName: "", onShowPanel: {}, onStopTask: {}, onNewConversation: {},
                                          onSettings: {}, onSetup: {}, onQuit: {}, studioMode: studio)
        addTeardownBlock { MainActor.assumeIsolated { status.removeStatusItemForTesting() } }
        let menu = try XCTUnwrap(status.menuForTesting)
        func item(_ title: String) -> NSMenuItem? { menu.items.first { $0.title == title } }
        let toggle = try XCTUnwrap(menu.items.firstIndex { $0.title == "Ukryj kulkę" })
        menu.performActionForItem(at: toggle)
        XCTAssertFalse(settings.appearance.showsOrb)
        XCTAssertNotNil(item("Pokaż kulkę"))
        XCTAssertNotNil(item("Mikrofon wyłączony"))
        XCTAssertEqual(item("Zatrzymaj zadanie")?.isEnabled, false)
        status.setListening(true)
        XCTAssertNotNil(item("Mikrofon słucha"))
        XCTAssertEqual(item("Zatrzymaj zadanie")?.isEnabled, true)
    }

    func testOrbSurfaceEndLettingThroughPreservesEveryOwnerPanelProperty() {
        let surface = OrbSurface(content: NSView(), size: CGSize(width: 282, height: 340), offscreen: true, hasShadow: true)
        let oldPanel = surface.panel
        oldPanel.level = .floating
        oldPanel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        oldPanel.sharingType = .none
        oldPanel.appearance = nil
        oldPanel.takesKeyboard = true
        oldPanel.setAccessibilitySubrole(.dialog)
        oldPanel.setAccessibilityTitle("Zezwól na nagrywanie ekranu")
        var eventHandled = false
        var afterCalled = false
        oldPanel.onEvent = { _ in eventHandled = true; return true }
        oldPanel.afterEvent = { _ in afterCalled = true }

        surface.show(fade: 0)
        surface.hold()
        surface.release()

        let fresh = surface.panel
        XCTAssertFalse(fresh === oldPanel, "endLettingThrough must replace the panel")
        XCTAssertEqual(fresh.level, .floating, "level must be preserved")
        XCTAssertEqual(fresh.collectionBehavior, [.moveToActiveSpace, .fullScreenAuxiliary], "collectionBehavior must be preserved")
        XCTAssertEqual(fresh.sharingType, .none, "sharingType must be preserved")
        XCTAssertTrue(fresh.hasShadow, "hasShadow must be preserved")
        XCTAssertNil(fresh.appearance, "appearance must be preserved")
        XCTAssertTrue(fresh.takesKeyboard, "takesKeyboard must be preserved")
        XCTAssertEqual(fresh.accessibilitySubrole(), .dialog, "accessibilitySubrole must be preserved")
        XCTAssertEqual(fresh.accessibilityTitle(), "Zezwól na nagrywanie ekranu", "accessibilityTitle must be preserved")
        XCTAssertNotNil(fresh.onEvent, "onEvent must be preserved")
        XCTAssertNotNil(fresh.afterEvent, "afterEvent must be preserved")
        if let synthetic = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                                              timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                              clickCount: 1, pressure: 1) {
            _ = fresh.onEvent?(synthetic)
            fresh.afterEvent?(synthetic)
        }
        XCTAssertTrue(eventHandled)
        XCTAssertTrue(afterCalled)
    }
}

/// The mapping from the bar's state, as a table.
@MainActor
final class OrbStatusTests: XCTestCase {
    private func state(_ change: (inout OrbStatus.Inputs) -> Void) -> OrbStatus {
        var inputs = OrbStatus.Inputs()
        change(&inputs)
        return OrbStatus.resolve(inputs)
    }

    func testEveryState() {
        usePolishInterface()
        let rows: [(String, OrbStatus, OrbState, String?, Bool)] = [
            ("rest", state { _ in }, .idle, nil, false),
            ("listening", state { $0.listening = true; $0.level = 0.4 }, .listening(level: 0.4), "Słucham", true),
            ("too loud", state { $0.listening = true; $0.level = 7 }, .listening(level: 1), "Słucham", true),
            ("words said", state { $0.transcribing = true }, .thinking, "Myślę", false),
            ("starting", state { $0.phase = .starting }, .thinking, "Zaczynam…", true),
            ("thinking", state { $0.phase = .thinking }, .thinking, "Myślę", true),
            ("acting", state { $0.phase = .acting }, .acting, "Pracuję", true),
            ("activity", state { $0.phase = .acting; $0.activity = "Klikam „Wyślij”" }, .acting, "Klikam „Wyślij”", true),
            ("writing", state { $0.phase = .thinking; $0.writingReply = true }, .answering, "Odpowiadam", true),
            ("consent", state { $0.phase = .confirming; $0.asksConsent = true }, .asking, "Czekam na zgodę", true),
            ("consent while listening", state { $0.listening = true; $0.asksConsent = true }, .asking, "Czekam na zgodę", true),
            ("voice question", state { $0.asksAboutVoice = true }, .asking, "Czekam na decyzję", true),
            ("paused", state { $0.phase = .paused; $0.writingReply = true }, .stopped, "Wstrzymano", true),
            ("listening while busy", state { $0.phase = .acting; $0.listening = true }, .listening(level: 0), "Słucham", true),
            ("clip", state { $0.clip = .recording }, .acting, "Nagrywam klip", true),
            ("done", state { $0.ending = .done }, .done, "Gotowe", false),
            ("stopped", state { $0.ending = .stopped }, .stopped, "Zatrzymano", false),
            ("failed", state { $0.phase = .error("x"); $0.ending = .failed }, .failed, "Nie udało się", false),
            ("a new task hides the old end", state { $0.phase = .thinking; $0.ending = .failed }, .thinking, "Myślę", true),
            ("first Esc", state { $0.phase = .acting; $0.escapeArmed = true }, .acting, "Jeszcze raz Esc, żeby zatrzymać", true),
        ]
        for (name, status, expected, text, canStop) in rows {
            XCTAssertEqual(status.state, expected, name)
            XCTAssertEqual(status.text, text, name)
            XCTAssertEqual(status.canStop, canStop, name)
            XCTAssertEqual(status.symbol.isEmpty, text == nil, "\(name): the words always have a sign")
            if !status.symbol.isEmpty { XCTAssertNotNil(NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil), status.symbol) }
        }
    }

    func testALongActivityIsCut() {
        let short = OrbStatus.shortened("Otwieram bardzo długą nazwę dokumentu w przeglądarce\ni jeszcze coś")
        XCTAssertLessThanOrEqual(short.count, OrbStatus.longestLabel)
        XCTAssertTrue(short.hasSuffix("…"))
        XCTAssertEqual(OrbStatus.shortened("Klikam"), "Klikam")
    }
}
