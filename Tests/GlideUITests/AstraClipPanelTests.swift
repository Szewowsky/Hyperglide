import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// What the real command bar shows for an Astra clip, driven through the calls AppDelegate makes.
/// The controller runs offscreen (never on the desktop, never takes the keyboard).
@MainActor
final class AstraClipPanelTests: XCTestCase {
    private var suite = ""
    private let clipText = "Na ekranie gra film o kotach. Lektor mówi, że koty śpią szesnaście godzin dziennie."

    private final class Delegate: PanelDelegate {
        var submitted: [String] = []
        var cancelledVoice = 0
        var toggledVoice = 0
        func panelSubmitted(_ text: String) { submitted.append(text) }
        func panelRequestedStop() {}
        func panelToggledVoice() { toggledVoice += 1 }
        func panelCancelledVoice() { cancelledVoice += 1 }
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    private func makePanel() -> (CommandPanelController, Delegate) {
        APIKeyStore.shared.usesKeychain = false
        usePolishInterface()
        suite = "app.glide.tests.clip-panel-\(UUID().uuidString)"
        let settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!, preferredLanguages: ["pl-PL"])
        settings.hybridBar = false
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let delegate = Delegate()
        panel.delegate = delegate
        return (panel, delegate)
    }

    override func tearDown() {
        InMemoryDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func wait(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func assertShowsDescription(_ panel: CommandPanelController, surface: CommandBarSurface,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let model = panel.model
        XCTAssertTrue(panel.isVisible, "the bar is on screen", file: file, line: line)
        XCTAssertEqual(model.surface, surface, file: file, line: line)
        XCTAssertTrue(model.sheetIsVisible, "the text shows below the row", file: file, line: line)
        XCTAssertEqual(model.latestReply?.text, "Astra: " + clipText, file: file, line: line)
        if surface == .conversation {
            XCTAssertTrue(model.showsHistory, file: file, line: line)
        }
    }

    // MARK: Issue 1: the clipText is visible

    /// Before the fix AppDelegate used `show()` + `agentSaid`: an idle bar without an outcome stayed Resting,
    /// so nobody without Speak replies saw the clipText. This is the old path, kept as the regression.
    func testOldShowAndAgentSaidPathLeftTheBarResting() {
        let (panel, _) = makePanel()
        panel.show()
        panel.agentSaid(AstraClipPolicy.displayText(clipText))
        XCTAssertEqual(panel.model.surface, .resting, "why the clip result needs its own call")
        panel.hide()
    }

    func testRestingBarShowsTheDescriptionAsFinishedWithTimeToReadIt() async {
        let (panel, delegate) = makePanel()
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.model.surface, .resting)

        panel.showClipResult(AstraClipPolicy.displayText(clipText), autoShown: true)

        assertShowsDescription(panel, surface: .finished)
        XCTAssertEqual(panel.model.headline.text, "Astra · opis klipu")
        XCTAssertTrue(panel.model.autoShown, "opened by the clip: hides again once read")
        // Reading time: at least the Finished minimum (8 s), so after a moment it is still on show.
        XCTAssertGreaterThanOrEqual(CommandBarTiming.collapseDelay(words: CommandBarTiming.wordCount(panel.model.latestReply?.text)), 8)
        await wait(0.6)
        assertShowsDescription(panel, surface: .finished)
        // Display only: nothing went to the field, the agent or Try Again.
        XCTAssertEqual(panel.model.input, "")
        XCTAssertNil(panel.model.retryInstruction)
        XCTAssertEqual(delegate.submitted, [])
        panel.hide()
    }

    func testFocusedBarShowsTheDescriptionInTheConversation() {
        let (panel, _) = makePanel()
        panel.focusInput()
        XCTAssertTrue(panel.model.panelIsKey)
        XCTAssertEqual(panel.model.surface, .typing)

        panel.showClipResult(AstraClipPolicy.displayText(clipText), autoShown: false)

        assertShowsDescription(panel, surface: .conversation)
        XCTAssertFalse(panel.model.autoShown, "the user opened the bar: it stays")
        XCTAssertEqual(panel.model.input, "")
        panel.hide()
    }

    func testDescriptionReplacesAnErrorOnShow() {
        let (panel, _) = makePanel()
        panel.show()
        panel.agentError("Astra: Brak uprawnień Nagrywania ekranu (Screen Recording).")
        XCTAssertEqual(panel.model.surface, .error)

        panel.showClipResult(AstraClipPolicy.displayText(clipText), autoShown: false)

        assertShowsDescription(panel, surface: .finished)
        XCTAssertNil(panel.model.newestError)
        panel.hide()
    }

    func testDescriptionAfterAPreviousTaskAndAfterATaskError() {
        let (panel, _) = makePanel()
        panel.agentTaskStarted("otwórz Safari")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid("Otworzyłem Safari.")
        panel.agentPhaseChanged(.idle)
        XCTAssertEqual(panel.model.surface, .finished)

        panel.showClipResult(AstraClipPolicy.displayText(clipText), autoShown: false)
        assertShowsDescription(panel, surface: .finished)
        XCTAssertEqual(panel.model.headline.text, "Astra · opis klipu")

        panel.agentTaskStarted("zrób coś")
        panel.agentPhaseChanged(.acting)
        panel.agentError("Nie udało się.")
        panel.agentPhaseChanged(.error("Nie udało się."))
        XCTAssertEqual(panel.model.surface, .error)
        panel.showClipResult(AstraClipPolicy.displayText(clipText), autoShown: false)
        assertShowsDescription(panel, surface: .finished)
        XCTAssertNil(panel.model.retryInstruction, "the clipText is not an instruction to run again")
        panel.hide()
    }

    func testDescriptionNeverCoversARunningTask() {
        let (panel, _) = makePanel()
        panel.agentTaskStarted("otwórz Safari")
        panel.agentPhaseChanged(.acting)
        let before = panel.model.messages.count

        panel.showClipResult(AstraClipPolicy.displayText(clipText), autoShown: false)

        XCTAssertEqual(panel.model.messages.count, before)
        XCTAssertNil(panel.model.outcome)
        XCTAssertEqual(panel.model.surface, .working)
        panel.agentPhaseChanged(.idle)
        panel.hide()
    }

    // MARK: Issue 2: the clip row

    func testClipRowStaysThroughALongAnalysisAndIsNotTheMicrophone() async {
        let (panel, _) = makePanel()
        panel.show()
        panel.setClipStatus(AstraClipPolicy.panelStatus(.recording, shortcut: "⌃⌥V", recordingStartedAt: Date()))
        XCTAssertEqual(panel.model.surface, .clip)
        XCTAssertFalse(panel.model.isListening, "recording the screen is not the microphone")
        XCTAssertEqual(panel.model.headline.text, "Astra nagrywa ekran i dźwięk")

        panel.setClipStatus(AstraClipPolicy.panelStatus(.analyzing, shortcut: "⌃⌥V"))
        XCTAssertEqual(panel.model.surface, .clip)
        // Longer than the 3 s a voice transcript may stay: the analysis status must still be there.
        await wait(CommandBarTiming.settleTimeout + 0.4)
        XCTAssertEqual(panel.model.surface, .clip)
        XCTAssertEqual(panel.model.clipStatus?.stage, .analyzing)
        XCTAssertEqual(panel.model.headline.text, "Astra analizuje klip…")

        panel.setClipStatus(nil)
        panel.showClipResult(AstraClipPolicy.displayText(clipText), autoShown: false)
        assertShowsDescription(panel, surface: .finished)
        panel.hide()
    }

    func testEndingTheClipLeavesDictationOnTheBarAlone() {
        let (panel, _) = makePanel()
        panel.show()
        panel.setClipStatus(AstraClipPolicy.panelStatus(.analyzing, shortcut: "⌃⌥V"))
        // Push-to-talk starts meanwhile and the clip is superseded (AppDelegate.supersedeAstraClip).
        panel.setListening(true)
        panel.setLiveTranscript("otwórz")
        panel.setClipStatus(nil)
        XCTAssertEqual(panel.model.surface, .listening)
        XCTAssertTrue(panel.model.isListening)
        XCTAssertEqual(panel.model.liveTranscript, "otwórz")
        panel.setListening(false)
        panel.hide()
    }

    func testEscapeAndTheCancelButtonCancelTheClip() {
        let (panel, delegate) = makePanel()
        panel.focusInput()
        panel.setClipStatus(AstraClipPolicy.panelStatus(.analyzing, shortcut: "⌃⌥V"))
        panel.model.onEscape()
        XCTAssertEqual(delegate.cancelledVoice, 1, "Esc in the bar cancels the clip")
        XCTAssertTrue(panel.isVisible, "and doesn't hide the bar")
        panel.model.onCancelClip()
        XCTAssertEqual(delegate.cancelledVoice, 2)
        panel.setClipStatus(nil)
        panel.hide()
    }

    func testHidingCancelsARecordingButNotAClipAlreadySent() {
        let (panel, delegate) = makePanel()
        panel.show()
        panel.setClipStatus(AstraClipPolicy.panelStatus(.analyzing, shortcut: "⌃⌥V"))
        panel.hide()
        XCTAssertEqual(delegate.cancelledVoice, 0, "sent: its clipText brings the bar back")

        panel.show()
        panel.setClipStatus(AstraClipPolicy.panelStatus(.recording, shortcut: "⌃⌥V", recordingStartedAt: Date()))
        panel.hide()
        XCTAssertEqual(delegate.cancelledVoice, 1)
        panel.setClipStatus(nil)
    }
}

final class AstraClipSurfaceTests: XCTestCase {
    typealias Inputs = CommandBarSurface.Inputs

    func testClipRowSitsAfterListeningAndBeforeEverythingIdle() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(clip: true)), .clip)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(settling: true, panelIsKey: true, newestIsError: true,
                                                        hasOutcome: true, clip: true)), .clip)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(listening: true, clip: true)), .listening)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(confirming: true, clip: true)), .confirming)
        XCTAssertEqual(CommandBarSurface.clip.width, CommandBarSurface.expandedWidth)
    }

    func testAFocusedBarShowsASingleClipDescription() {
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(panelIsKey: true, messageCount: 1, hasOutcome: true)), .typing,
                       "a task's lone instruction still reads as typing")
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(panelIsKey: true, messageCount: 1, hasOutcome: true,
                                                        hasStandaloneReply: true)), .conversation)
        XCTAssertEqual(CommandBarSurface.resolve(Inputs(messageCount: 1, hasOutcome: true, hasStandaloneReply: true)), .finished)
    }
}
