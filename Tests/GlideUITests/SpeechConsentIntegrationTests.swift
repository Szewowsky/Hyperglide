import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// R6 where the app's parts meet (`SpeechAndStopCoordinator`): a voice start refused for Apple Speech, a withdrawn yes, Stop
/// from the menu and "Użyj tylko modelu na Macu". The real settings (isolated defaults), the real bar (offscreen) and the
/// real local router; the agent, the microphone, the model store and Settings are stand-ins. Nothing listens or leaves.
@MainActor
final class SpeechConsentIntegrationTests: XCTestCase {
    private var suite = ""
    private var settings: AppSettings!
    private var panel: CommandPanelController!
    private var router: LocalCommandRouter!
    private var coordinator: SpeechAndStopCoordinator!
    /// `dropVoice` calls: listening, a hold with its pre-roll, starts and transcripts of that moment dropped.
    private var voiceDrops = 0
    /// What the stand-in `dropVoice` does besides counting (default: nothing, as the app's when nothing reads as active).
    private var onDropVoice: () -> Void = {}
    private var agentStops = 0

    override func setUp() async throws {
        try await super.setUp()
        suite = "app.glide.tests.speech-consent-integration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        router = LocalCommandRouter(
            settings: settings,
            confirm: { _ in false },
            hideBar: {}, openSettings: {}, clearDrawings: {}, newConversation: {},
            setRecording: { _ in }, setConversation: { _ in }, feedback: { _, _ in },
            actions: LocalCommandActions(openT3: { _, _ in "" }, screenStudio: { _, _ in "" }, note: { _, _ in "" }),
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] }),
            shouldHideBarOnRecordingStart: { false })
        coordinator = SpeechAndStopCoordinator(
            settings: settings, panel: panel, localCommands: router,
            agentIsBusy: { false },
            stopAgent: { [weak self] in self?.agentStops += 1 },
            dropVoice: { [weak self] in
                self?.voiceDrops += 1
                self?.onDropVoice()
            })
    }

    override func tearDown() async throws {
        panel?.hide()
        coordinator = nil
        router = nil
        panel = nil
        settings = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    // MARK: A withdrawn yes

    /// The yes taken back (Settings, the bar) drops the microphone's state in the change itself, as a change of mode does:
    /// no turn of the run loop for a late word. A yes given again starts nothing; the agent and the mode stay.
    func testWithdrawnYesDropsVoiceAtOnceAndAYesStartsNothing() {
        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(voiceDrops, 0, "a no without a yes before it ends nothing")
        settings.setAppleSpeechConsent(.granted)
        XCTAssertEqual(voiceDrops, 0, "a yes starts and ends nothing")

        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(voiceDrops, 1, "synchronously, within the change")
        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(voiceDrops, 1, "the same answer again is no change")

        settings.setAppleSpeechConsent(.granted)
        XCTAssertEqual(voiceDrops, 1)
        settings.setAppleSpeechConsent(.undecided)
        XCTAssertEqual(voiceDrops, 2, "any way out of the yes")

        XCTAssertEqual(agentStops, 0)
        XCTAssertFalse(panel.hasPendingAppleSpeechConsent, "nothing asks by itself")
    }

    /// The listener's own subscription ran first and stopped the engine, so the app's `dropVoice` reads nothing as active
    /// and leaves the bar alone (the stand-in only records what it sees). The bar still stops showing the microphone, live
    /// words and words being finished, at once; the draft and a clip's row stay, and no card comes up. Then the same with
    /// a start still under way (the bar shows the microphone, nothing heard yet).
    func testWithdrawnYesClearsTheBarAfterTheListenerAlreadyStopped() {
        let clip = CommandBarClipStatus(stage: .analyzing, title: "Astra", detail: "", startedAt: nil)
        // As the app's `dropVoice` with the engine already stopped: no session reads as active, so it leaves the bar alone.
        var barListeningSeenByDropVoice: [Bool] = []
        onDropVoice = { [unowned self] in barListeningSeenByDropVoice.append(self.panel.model.isListening) }
        settings.setAppleSpeechConsent(.granted)
        panel.show()
        panel.setClipStatus(clip)
        panel.model.input = "nowszy szkic"
        panel.setListening(true)
        panel.setLiveTranscript("pokaż gdzie")
        panel.beginVoiceTranscribing(preview: "pokaż gdzie jest")
        XCTAssertNotNil(panel.model.settlingTranscript)

        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(barListeningSeenByDropVoice, [true], "dropVoice ran with the bar still listening")
        XCTAssertFalse(panel.model.isListening)
        XCTAssertNil(panel.model.liveTranscript)
        XCTAssertNil(panel.model.settlingTranscript)
        XCTAssertEqual(panel.model.input, "nowszy szkic")
        XCTAssertEqual(panel.model.clipStatus, clip)
        XCTAssertFalse(panel.hasPendingAppleSpeechConsent, "no card after a withdrawal")

        // A start under way: the bar shows the microphone before the listener has anything.
        settings.setAppleSpeechConsent(.granted)
        panel.setListening(true)
        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(voiceDrops, 2)
        XCTAssertEqual(barListeningSeenByDropVoice, [true, true])
        XCTAssertFalse(panel.model.isListening)
        XCTAssertEqual(panel.model.input, "nowszy szkic")
        XCTAssertEqual(panel.model.clipStatus, clip)
    }

    // MARK: A refused start

    /// No answer yet: the bar's card asks, the microphone stays off and the draft stays. A second refused start (a new
    /// hold, ⌃⌥D again) finds the same card, never a second one.
    func testStartWithoutAnswerAsksOnceAndKeepsTheDraft() throws {
        panel.model.input = "nowszy szkic"
        XCTAssertTrue(coordinator.voiceStartRefused(SpeechListenerError.appleSpeechConsentRequired))
        let id = try XCTUnwrap(panel.model.appleSpeechRequestID)
        XCTAssertTrue(coordinator.voiceStartRefused(SpeechListenerError.appleSpeechConsentRequired))
        XCTAssertEqual(panel.model.appleSpeechRequestID, id)
        XCTAssertNil(panel.model.newestError, "a question, not an error")
        XCTAssertEqual(panel.model.input, "nowszy szkic")
        XCTAssertEqual(settings.appleSpeechConsent, .undecided, "asking saves nothing")
        XCTAssertEqual(voiceDrops, 0)
    }

    /// After a no: no card (asking again is the user's, in Settings → Głos), the reason as an error line, the field with
    /// the newer draft. The same whichever of the two errors the listener threw.
    func testStartAfterNoReturnsToTypingWithoutAsking() {
        settings.setAppleSpeechConsent(.denied)
        panel.model.input = "nowszy szkic"
        for error in [SpeechListenerError.appleSpeechDenied, .appleSpeechConsentRequired] {
            XCTAssertTrue(coordinator.voiceStartRefused(error))
            XCTAssertFalse(panel.hasPendingAppleSpeechConsent, "\(error)")
            XCTAssertEqual(panel.model.newestError?.text, SpeechListenerError.appleSpeechDenied.localizedDescription)
            XCTAssertEqual(panel.model.input, "nowszy szkic")
        }
        XCTAssertEqual(settings.appleSpeechConsent, .denied)
    }

    /// A yes given while the refused start was on its way: nothing asks, nothing shows, nothing starts again.
    func testStartRefusedAfterAYesMeanwhileDoesNothing() {
        settings.setAppleSpeechConsent(.granted)
        XCTAssertTrue(coordinator.voiceStartRefused(SpeechListenerError.appleSpeechConsentRequired))
        XCTAssertFalse(panel.hasPendingAppleSpeechConsent)
        XCTAssertNil(panel.model.newestError)
    }

    /// The hold's own model isn't ready: the reason and the field, never the card (Apple was not going to get the voice).
    /// Any other error stays the caller's, shown as before.
    func testMissingOnMacModelReturnsToTypingAndOtherErrorsStayTheCallers() {
        XCTAssertTrue(coordinator.voiceStartRefused(SpeechListenerError.localModelNotReady))
        XCTAssertFalse(panel.hasPendingAppleSpeechConsent)
        XCTAssertEqual(panel.model.newestError?.text, SpeechListenerError.localModelNotReady.localizedDescription)

        XCTAssertFalse(coordinator.voiceStartRefused(SpeechListenerError.microphoneDenied))
        XCTAssertFalse(coordinator.voiceStartRefused(CancellationError()))
        XCTAssertFalse(panel.hasPendingAppleSpeechConsent)
    }

    // MARK: Stop from the menu

    /// The card waiting alone enables the menu's Stop Task, which withdraws it unanswered: no task to mark, nothing saved.
    func testMenuStopWithdrawsTheCardAndSavesNothing() throws {
        XCTAssertFalse(coordinator.hasOtherStoppableWork)
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertTrue(coordinator.hasOtherStoppableWork)

        coordinator.stop()
        XCTAssertFalse(panel.hasPendingAppleSpeechConsent)
        XCTAssertFalse(coordinator.hasOtherStoppableWork)
        XCTAssertFalse(panel.model.stopRequested, "no task to mark")
        XCTAssertEqual(agentStops, 0)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
    }

    // MARK: "Użyj tylko modelu na Macu"

    /// The hold goes to the on-Mac model as the user's own choice, and holding is on. Settings → Głos opens unless a model
    /// covering the language is ready now; no model is switched and the answer and AI stay as they were.
    func testUseLocalSpeechKeepsTheHoldOnTheMacAndOpensVoiceOnlyWithoutAReadyModel() {
        settings.setAppleSpeechConsent(.denied)
        settings.voiceLocale = "pl-PL"
        settings.pushToTalk = false
        let aiState = settings.aiActivationState
        var opened = 0

        settings.voiceAccuracy = .appleOnly
        coordinator.useLocalSpeech(modelReady: { _ in true }, openVoiceSettings: { opened += 1 })
        XCTAssertTrue(settings.localPushToTalk)
        XCTAssertTrue(settings.localPushToTalkWasChosen, "never handed to Apple")
        XCTAssertTrue(settings.pushToTalk)
        XCTAssertEqual(opened, 1, "Apple only covers no language on the Mac: the choice is fixed in Settings")
        XCTAssertEqual(settings.voiceAccuracy, .appleOnly, "no other model picked")

        settings.voiceAccuracy = .parakeetV3
        coordinator.useLocalSpeech(modelReady: { _ in false }, openVoiceSettings: { opened += 1 })
        XCTAssertEqual(opened, 2, "not ready (on disk only, loading or failed): Settings opens, nothing downloads")

        coordinator.useLocalSpeech(modelReady: { $0 == .parakeetV3 }, openVoiceSettings: { opened += 1 })
        XCTAssertEqual(opened, 2, "ready: the next hold uses it")

        XCTAssertEqual(settings.voiceAccuracy, .parakeetV3)
        XCTAssertEqual(settings.appleSpeechConsent, .denied)
        XCTAssertEqual(settings.aiActivationState, aiState)
        XCTAssertEqual(voiceDrops, 0)
    }

    /// What the app passes as `modelReady`, on real stores in a temporary folder: only a model loaded for exactly that
    /// choice is ready. One only on disk, one that failed to load, or another selection is not; nothing downloads (the
    /// failing store says its model is on disk, and its loader fails at once).
    func testOnlyALoadedModelOfThatChoiceCountsAsReady() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let perf = PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false })

        let loaded = VoiceModelStore(selection: .parakeetV3, root: root, decoder: { _, _ in .text("") },
                                     perf: perf, observeMemoryPressure: false)
        XCTAssertTrue(SpeechAndStopCoordinator.localModelReady(.parakeetV3, in: loaded))
        XCTAssertFalse(SpeechAndStopCoordinator.localModelReady(.best, in: loaded), "another choice")

        let onDisk = VoiceModelStore(selection: .parakeetV3, root: root, isDownloaded: { _, _ in true },
                                     perf: perf, observeMemoryPressure: false)
        XCTAssertEqual(onDisk.state, .notLoaded)
        XCTAssertFalse(SpeechAndStopCoordinator.localModelReady(.parakeetV3, in: onDisk), "installed is not ready")

        let failing = VoiceModelStore(selection: .parakeetV3, root: root,
                                      loader: { _, _ in throw CocoaError(.fileReadCorruptFile) },
                                      isDownloaded: { _, _ in true }, perf: perf, observeMemoryPressure: false)
        failing.prepare()
        XCTAssertFalse(SpeechAndStopCoordinator.localModelReady(.parakeetV3, in: failing), "loading is not ready")
        await failing.waitForPreparation()
        guard case .failed = failing.state else { return XCTFail("expected a failed model, got \(failing.state)") }
        XCTAssertFalse(SpeechAndStopCoordinator.localModelReady(.parakeetV3, in: failing), "failed is not ready")
    }
}
