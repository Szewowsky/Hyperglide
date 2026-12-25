import AVFoundation
import Combine
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Integration tests for ticket 12 (C1: "Hej Hyperglide, otwórz Notatki"):
/// K1: Enable/disable via PL/EN local commands, orb menu, status menu, Settings → Voice; mic opens ONLY after clicking "Turn on".
/// K2: Open question declines on "nie"/"anuluj"/"stop" + Polish mishearings; "tak" and everything else shows "Zatwierdź kliknięciem" and sends nothing.
/// K3: Late result relative to a vanished/changed/newly-opened question is discarded, never becomes a command or steer.
/// K4: "Hej Hyperglide, stop" always stops the task.
/// Plus wake-only cue feedback suppression, > 30 s too-long feedback, 2-second brief-pause grace, and zero disk persistence.
@MainActor
final class StandbyCommandIntegrationTests: XCTestCase {

    // MARK: - Helpers

    private final class MockMic: OpenMicrophone, @unchecked Sendable {
        let notificationSource: AnyObject = NSObject()
        private let lock = NSLock()
        private var sink: SpeechAudioSink
        private var closed = false
        private let onClose: @Sendable () -> Void

        init(sink: SpeechAudioSink, onClose: @escaping @Sendable () -> Void) {
            self.sink = sink
            self.onClose = onClose
        }

        var isRunning: Bool { lock.withLock { !closed } }

        func close() {
            let notify = lock.withLock { () -> Bool in
                guard !closed else { return false }
                closed = true
                return true
            }
            if notify { onClose() }
        }

        func feed(_ samples: [Float], rate: Double = 16_000) {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { return }
            let chunkFrames = max(1, Int(rate * 0.1))
            var offset = 0
            while offset < samples.count {
                let length = min(chunkFrames, samples.count - offset)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)),
                      let ch = buffer.floatChannelData?[0] else { return }
                buffer.frameLength = AVAudioFrameCount(length)
                samples.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress { ch.update(from: base.advanced(by: offset), count: length) }
                }
                let activeSink = lock.withLock { closed ? nil : sink }
                activeSink?.consume(buffer)
                offset += length
            }
        }
    }

    private final class MicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _opened = 0
        private var _closed = 0
        private var _mics: [MockMic] = []
        var openCount: Int { lock.withLock { _opened } }
        var currentlyOpen: Int { lock.withLock { _opened - _closed } }
        var latestMic: MockMic? { lock.withLock { _mics.last } }

        func open(uid: String, sink: SpeechAudioSink, stillWanted: @Sendable () -> Bool) throws -> any OpenMicrophone {
            guard stillWanted() else { throw CancellationError() }
            let mic = MockMic(sink: sink) { [weak self] in self?.lock.withLock { self?._closed += 1 } }
            lock.withLock {
                _opened += 1
                _mics.append(mic)
            }
            return mic
        }
    }

    @MainActor
    private final class FakeSleeper {
        private var waiters: [(TimeInterval, CheckedContinuation<Void, Never>)] = []
        var hasWaiter: Bool { !waiters.isEmpty }
        func sleep(_ seconds: TimeInterval) async {
            await withCheckedContinuation { waiters.append((seconds, $0)) }
        }
        func fireAll() {
            let list = waiters
            waiters = []
            for (_, cont) in list { cont.resume() }
        }
    }

    private final class TranscriptBox: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [ModelTranscriptOutcome] = []
        private var fallback: ModelTranscriptOutcome = .text("")

        func enqueue(_ outcomes: ModelTranscriptOutcome...) {
            lock.withLock { queue.append(contentsOf: outcomes) }
        }

        func next() -> ModelTranscriptOutcome {
            lock.withLock {
                if !queue.isEmpty { return queue.removeFirst() }
                return fallback
            }
        }
    }

    private static func speech(seconds: Double, amplitude: Float = 0.25) -> [Float] {
        let n = Int(seconds * 16_000)
        return (0..<n).map { i in amplitude * sin(Float(2 * Double.pi * 440 * Double(i) / 16_000)) }
    }

    private static func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    private func clickEvent(at timestamp: TimeInterval) -> NSEvent? {
        NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )
    }

    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval
        init(_ initial: TimeInterval) { self.value = initial }
        var now: TimeInterval { lock.withLock { value } }
        func advance(_ delta: TimeInterval) { lock.withLock { value += delta } }
    }

    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private func makeHarness(
        language: InterfaceLanguage = .polish,
        voiceLocale: String = "pl-PL",
        modelInstalled: Bool = true,
        modelReady: Bool = true,
        microphoneAllowed: @escaping @MainActor () -> Bool = { true },
        microphoneAuthorizationStatus: @escaping @MainActor () -> AVAuthorizationStatus = { .authorized },
        requestMicrophonePermission: @escaping @MainActor () async -> AVAuthorizationStatus = { .authorized },
        scheduleHardware: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() },
        transcripts: TranscriptBox = TranscriptBox(),
        downloader: VoiceModelStore.Downloader? = nil,
        loader: VoiceModelStore.Loader? = nil
    ) -> (
        settings: AppSettings,
        defaults: UserDefaults,
        suite: String,
        store: VoiceModelStore,
        panel: CommandPanelController,
        micCounter: MicCounter,
        micCoordinator: MicrophoneCoordinator,
        standbyCoordinator: StandbyCoordinator,
        uiState: StandbyUIState,
        clock: () -> TimeInterval,
        advanceClock: (TimeInterval) -> Void,
        submitted: () -> [String],
        notices: () -> [String],
        announcements: () -> [String],
        stopCalls: () -> Int,
        cueCalls: () -> Int
    ) {
        let suite = "app.glide.tests.standby-12-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults, preferredLanguages: [voiceLocale])
        settings.interfaceLanguage = language
        settings.voiceLocale = voiceLocale
        settings.voiceAccuracy = .parakeetV3
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        let studio = GlideStudioMode(defaults: defaults)
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)

        let clockBox = ClockBox(100.0)
        panel.uptime = { clockBox.now }
        panel.currentInputEvent = { [weak self] in self?.clickEvent(at: clockBox.now) }
        panel.isVoiceOverRunning = { false }

        let readyDecoder: VoiceModelStore.Decoder = { _, _ in transcripts.next() }
        let defaultLoader: VoiceModelStore.Loader = { _, _ in { _, _ in transcripts.next() } }
        let store = VoiceModelStore(
            selection: .parakeetV3,
            parakeetDecoder: modelReady ? readyDecoder : nil,
            loader: loader ?? defaultLoader,
            downloader: downloader,
            isDownloaded: { _, _ in modelInstalled },
            perf: PerfTrace(isEnabled: { false }),
            observeMemoryPressure: false
        )

        let micCounter = MicCounter()
        let coordEnv = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try micCounter.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: microphoneAllowed,
            hasInputDevice: { _ in true },
            readLivePresence: { LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false) },
            scheduleHardware: scheduleHardware,
            now: { clockBox.now },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let micCoordinator = MicrophoneCoordinator(
            voiceModel: store,
            localeIdentifier: voiceLocale,
            environment: coordEnv
        )

        var submittedCommands: [String] = []
        var shownNotices: [String] = []
        var spokenAnnouncements: [String] = []
        var stops = 0
        var cues = 0
        let uiState = StandbyUIState()
        uiState.announce = { spokenAnnouncements.append($0) }

        let standbyCoordinator = StandbyCoordinator(
            settings: settings,
            voiceModel: store,
            microphoneCoordinator: micCoordinator,
            panel: panel,
            uiState: uiState,
            microphoneAuthorizationStatus: microphoneAuthorizationStatus,
            requestMicrophonePermission: requestMicrophonePermission,
            playWakeCue: { cues += 1 },
            showNotice: { shownNotices.append($0) },
            stopTask: {
                stops += 1
                panel.debugDeclineConfirmation()
                panel.cancelAppleSpeechConsent()
            },
            submitCommand: { submittedCommands.append($0) }
        )

        return (
            settings, defaults, suite, store, panel, micCounter, micCoordinator, standbyCoordinator, uiState,
            { clockBox.now }, { clockBox.advance($0) }, { submittedCommands }, { shownNotices }, { spokenAnnouncements },
            { stops }, { cues }
        )
    }

    // MARK: - K1: Commands PL/EN, menus, Settings, first-enable card gating, model download, unsupported language

    func testK1LocalCommandsPolishAndEnglishNeverReachModel() {
        XCTAssertEqual(LocalCommand.recognize("Włącz czuwanie"), .glide(.standby(true)))
        XCTAssertEqual(LocalCommand.recognize("Wyłącz czuwanie"), .glide(.standby(false)))
        XCTAssertEqual(LocalCommand.recognize("Turn on standby"), .glide(.standby(true)))
        XCTAssertEqual(LocalCommand.recognize("Turn off standby"), .glide(.standby(false)))

        let h = makeHarness()
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }
        var routerToggles: [Bool] = []
        let router = LocalCommandRouter(
            settings: h.settings,
            hideBar: {}, openSettings: {}, clearDrawings: {},
            setRecording: { _ in }, setConversation: { _ in },
            setStandby: { routerToggles.append($0) },
            feedback: { _, _ in }
        )

        XCTAssertTrue(router.handle("Włącz czuwanie", agentBusy: false))
        XCTAssertTrue(router.handle("Wyłącz czuwanie", agentBusy: true), "turning off works even during busy task")
        XCTAssertTrue(router.handle("Turn on standby", agentBusy: false))
        XCTAssertTrue(router.handle("Turn off standby", agentBusy: false))
        XCTAssertEqual(routerToggles, [true, false, true, false])
    }

    func testK1FirstEnableCardGatesMicrophoneFromAllEntryPointsAndTurnsOffImmediately() throws {
        usePolishInterface()
        let h = makeHarness()
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }
        let studio = GlideStudioMode(defaults: h.defaults)
        let statusItem = StatusItemController(
            settings: h.settings, hotKeyName: "⌃⌥Space",
            onShowPanel: {}, onStopTask: {}, onNewConversation: {},
            onSettings: {}, onSetup: {}, onQuit: {},
            studioMode: studio, standby: h.uiState
        )
        defer { statusItem.removeStatusItemForTesting() }

        let orb = OrbController(
            bar: h.panel, settings: h.settings, defaults: h.defaults, offscreen: true,
            studioMode: studio, standby: h.uiState, toggleBar: {}, openAppearance: {}
        )

        // Default is OFF, nothing persisted to UserDefaults.
        XCTAssertFalse(h.uiState.isEnabled)
        XCTAssertEqual(h.micCounter.openCount, 0)

        // 1. Trigger from Settings / UIState -> shows first-enable card, mic stays CLOSED!
        h.uiState.requestToggle(true)
        XCTAssertTrue(h.panel.hasPendingStandbyConsent)
        XCTAssertEqual(h.micCounter.openCount, 0, "microphone must NOT open before clicking Turn on")
        XCTAssertFalse(h.uiState.isEnabled)

        // 2. Return key MUST NOT approve; too-early click (< 0.4 s) MUST NOT approve!
        h.panel.model.onReturn()
        XCTAssertTrue(h.panel.hasPendingStandbyConsent)
        XCTAssertEqual(h.micCounter.openCount, 0)
        let cardID1 = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        h.panel.model.onStandbyConsentAnswer(cardID1, .turnOn) // 0.0 s elapsed (< 0.4 s)
        XCTAssertTrue(h.panel.hasPendingStandbyConsent)
        XCTAssertEqual(h.panel.model.standbyConsentCard?.attemptRefused, true)
        XCTAssertEqual(h.micCounter.openCount, 0)

        // 3. "Not now" closes card without opening mic.
        h.panel.model.onStandbyConsentAnswer(cardID1, .notNow)
        XCTAssertFalse(h.panel.hasPendingStandbyConsent)
        XCTAssertEqual(h.micCounter.openCount, 0)
        XCTAssertFalse(h.uiState.isEnabled)

        // 4. Trigger from Orb menu -> still first enable -> shows card, mic closed until click after 0.4 s!
        let orbMenu = orb.makeMenu()
        let orbToggleIdx = try XCTUnwrap(orbMenu.items.firstIndex { $0.title == "Włącz czuwanie" })
        orbMenu.performActionForItem(at: orbToggleIdx)
        XCTAssertTrue(h.panel.hasPendingStandbyConsent)
        XCTAssertEqual(h.micCounter.openCount, 0)

        // Advance clock past 0.4 s and click "Włącz" -> NOW microphone opens!
        let cardID2 = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(cardID2, .turnOn)
        XCTAssertFalse(h.panel.hasPendingStandbyConsent)
        XCTAssertTrue(h.uiState.isEnabled)
        XCTAssertEqual(h.micCounter.openCount, 1)
        XCTAssertEqual(h.micCounter.currentlyOpen, 1)
        XCTAssertEqual(h.notices().last, L10n.tr("standby.turned_on"))

        // Status menu shows active status line and "Wyłącz czuwanie" (no checkmark).
        let statusMenu = try XCTUnwrap(statusItem.menuForTesting)
        statusItem.menuWillOpen(statusMenu)
        XCTAssertTrue(statusMenu.items.contains { $0.title == "Czuwam: mikrofon jest otwarty" && !$0.isHidden && !$0.isEnabled })
        let turnOffIdx = try XCTUnwrap(statusMenu.items.firstIndex { $0.title == "Wyłącz czuwanie" })
        XCTAssertEqual(statusMenu.items[turnOffIdx].state, .off, "no checkmark")

        // 5. Clicking "Wyłącz czuwanie" turns off IMMEDIATELY without asking!
        statusMenu.performActionForItem(at: turnOffIdx)
        XCTAssertFalse(h.uiState.isEnabled)
        XCTAssertFalse(h.panel.hasPendingStandbyConsent)
        XCTAssertEqual(h.micCounter.currentlyOpen, 0)
        XCTAssertEqual(h.notices().last, L10n.tr("standby.turned_off"))
    }

    func testK1MissingModelDownloadUpdatesCardWithoutAutoEnablingAndUnsupportedLanguageHidesTurnOn() async throws {
        // 1. Model not downloaded: offers download, after download returns to "Turn on" WITHOUT auto-enabling.
        let downloaded = FlagBox()
        let h = makeHarness(
            modelInstalled: false,
            modelReady: false,
            downloader: { _, _, progress in
                progress(0.5)
                downloaded.set()
            },
            loader: { _, _ in { _, _ in .text("") } }
        )
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }
        h.standbyCoordinator.requestStandby(true)
        let card = try XCTUnwrap(h.panel.model.standbyConsentCard)
        XCTAssertEqual(card.modelStatus, .notDownloaded)
        XCTAssertEqual(h.micCounter.openCount, 0)

        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(card.id, .downloadModel)
        await h.store.waitForParakeetStandbyPreparation()
        XCTAssertTrue(downloaded.isSet)
        XCTAssertTrue(h.panel.hasPendingStandbyConsent, "card stays open after download")
        XCTAssertEqual(h.panel.model.standbyConsentCard?.modelStatus, .ready)
        XCTAssertEqual(h.micCounter.openCount, 0, "must NOT auto-enable or open mic after download")

        // 2. Unsupported language (e.g. ja-JP): card reports unsupported language and refuses .turnOn.
        let unsupported = makeHarness(language: .english, voiceLocale: "ja-JP", modelInstalled: true, modelReady: true)
        defer {
            unsupported.panel.hide()
            unsupported.defaults.removePersistentDomain(forName: unsupported.suite)
        }
        unsupported.standbyCoordinator.requestStandby(true)
        let langCard = try XCTUnwrap(unsupported.panel.model.standbyConsentCard)
        XCTAssertNotNil(langCard.unsupportedLanguageName)
        unsupported.advanceClock(0.5)
        unsupported.panel.model.onStandbyConsentAnswer(langCard.id, .turnOn)
        XCTAssertEqual(unsupported.micCounter.openCount, 0, "unsupported language must never open mic")
    }

    // MARK: - K2, K3, K4: Open questions, late transcripts, stop, wake-only cue suppression, >30s

    func testK2OpenQuestionDeclinesOnNoAndShowsApproveByClickOnYesWithoutSendingAnything() async throws {
        usePolishInterface()
        let transcripts = TranscriptBox()
        let h = makeHarness(transcripts: transcripts)
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        // Enable standby through card.
        h.standbyCoordinator.requestStandby(true)
        let cardID = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(cardID, .turnOn)
        let mic = try XCTUnwrap(h.micCounter.latestMic)

        // Open an action confirmation question.
        let confirmTask = Task { await h.panel.agentConfirm("Wysłać wiadomość do Marty?") }
        await until { h.panel.currentQuestionToken() != nil }
        XCTAssertNotNil(h.panel.currentQuestionToken())

        // 1. "Hej Hyperglide, tak" -> shows "Zatwierdź kliknięciem", question stays open, NOTHING sent!
        transcripts.enqueue(.text("Hej Hyperglide tak"), .text("Hej Hyperglide tak"))
        mic.feed(Self.silence(seconds: 0.2))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()

        XCTAssertNotNil(h.panel.currentQuestionToken(), "question must stay open after 'tak'")
        XCTAssertEqual(h.panel.model.confirmationVoiceRefusal, L10n.tr("standby.approve_by_click"))
        XCTAssertTrue(h.submitted().isEmpty, "nothing may leave to the agent")

        // 2. "Hej Hyperglide, nie" -> declines the question, NOTHING sent!
        transcripts.enqueue(.text("Hej Hyperglide nie"), .text("Hej Hyperglide nie"))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()

        let approved = await confirmTask.value
        XCTAssertFalse(approved, "'Hej Hyperglide, nie' must decline the open question")
        XCTAssertTrue(h.submitted().isEmpty, "declining never sends text to the agent")
    }

    func testK3LateUtteranceAfterQuestionDisappearsIsDiscardedAndNeverBecomesCommand() async throws {
        let transcripts = TranscriptBox()
        let h = makeHarness(transcripts: transcripts)
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        h.standbyCoordinator.requestStandby(true)
        let cardID = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(cardID, .turnOn)
        let mic = try XCTUnwrap(h.micCounter.latestMic)

        // Open question Q1 BEFORE user begins speaking.
        let confirmTask = Task { await h.panel.agentConfirm("Usunąć plik?") }
        await until { h.panel.currentQuestionToken() != nil }

        // User starts speaking while Q1 is open (prefix check matches).
        transcripts.enqueue(.text("Hej Hyperglide"), .text("Hej Hyperglide otwórz Notatki"))
        mic.feed(Self.silence(seconds: 0.2))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()

        // Q1 is dismissed BEFORE final command finishes decoding!
        h.panel.debugDeclineConfirmation()
        _ = await confirmTask.value
        XCTAssertNil(h.panel.currentQuestionToken())

        // Now utterance finishes -> MUST be discarded (never sent to agent as a command/steer)!
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        XCTAssertTrue(h.submitted().isEmpty, "late result after question closed must NEVER become a command")
    }

    func testK4HeyHyperglideStopAlwaysStopsTaskAndNormalCommandRoutesToAgent() async throws {
        let transcripts = TranscriptBox()
        let h = makeHarness(transcripts: transcripts)
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        h.standbyCoordinator.requestStandby(true)
        let cardID = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(cardID, .turnOn)
        let mic = try XCTUnwrap(h.micCounter.latestMic)

        // 1. "Hej Hyperglide, stop" stops the task without sending to agent.
        transcripts.enqueue(.text("Hej Hyperglide stop"), .text("Hej Hyperglide stop"))
        mic.feed(Self.silence(seconds: 0.2))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        XCTAssertEqual(h.stopCalls(), 1)
        XCTAssertTrue(h.submitted().isEmpty)

        // 2. "Hej Hyperglide, otwórz Notatki" submits cleanly to command routing.
        transcripts.enqueue(.text("Hej Hyperglide otwórz"), .text("Hej Hyperglide otwórz Notatki"))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        XCTAssertEqual(h.submitted(), ["otwórz Notatki"])
    }

    func testWakeOnlyCueSuppressesSpeakerBleedAndBriefPauseGraceWaitsTwoSeconds() async throws {
        let transcripts = TranscriptBox()
        let h = makeHarness(transcripts: transcripts)
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        h.standbyCoordinator.requestStandby(true)
        let cardID = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(cardID, .turnOn)
        let mic = try XCTUnwrap(h.micCounter.latestMic)

        // Wake-only ("Hej Hyperglide") -> plays cue AND suppresses 0.25 s of incoming audio.
        transcripts.enqueue(.text("Hej Hyperglide"), .text("Hej Hyperglide"))
        mic.feed(Self.silence(seconds: 0.2))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        XCTAssertEqual(h.cueCalls(), 1)
        XCTAssertEqual(h.micCoordinator.standbyPhase, .listeningCommand)

        // Loud audio during the 0.25 s cue window (simulated speaker bleed) MUST NOT trigger capture!
        mic.feed(Self.speech(seconds: 0.2, amplitude: 0.8))
        XCTAssertFalse(h.micCoordinator.standbySession.recorder.containsNonZeroSamples,
                       "cue sound bleeding into mic must not be recorded as speech")

        // Verify 2-second grace period on `StandbyUIState` for brief pauses.
        let sleeper = FakeSleeper()
        let ui = StandbyUIState()
        var announcements: [String] = []
        ui.announce = { announcements.append($0) }
        ui.sleep = { await sleeper.sleep($0) }

        ui.update(enabled: true, microphoneOpen: true, phase: .watching, pauseReasons: [])
        XCTAssertEqual(ui.orbDisplay, .watching)
        XCTAssertEqual(announcements.count, 1)

        // Brief pause (.replySpeaking) < 2 s: orb stays .watching, zero extra VoiceOver announcement.
        ui.update(enabled: true, microphoneOpen: false, phase: .off, pauseReasons: [.replySpeaking])
        XCTAssertEqual(ui.orbDisplay, .watching, "brief pause under 2 s must not flicker orb")
        XCTAssertEqual(announcements.count, 1)

        // Pause lasts >= 2 s -> switches to .paused and announces once.
        await until { sleeper.hasWaiter }
        sleeper.fireAll()
        await until { ui.orbDisplay == .paused }
        XCTAssertEqual(ui.orbDisplay, .paused)
        XCTAssertEqual(announcements.count, 2)

        // Verify OrbStatus precedence: "Czuwam" is .idle with `ear`, never leaks conversation text.
        usePolishInterface()
        let watchingStatus = OrbStatus.resolve(.init(standby: .watching))
        XCTAssertEqual(watchingStatus.state, .idle)
        XCTAssertEqual(watchingStatus.text, "Czuwam")
        XCTAssertEqual(watchingStatus.symbol, "ear")
        XCTAssertFalse(watchingStatus.canStop)

        let pausedStatus = OrbStatus.resolve(.init(standby: .paused))
        XCTAssertEqual(pausedStatus.state, .idle)
        XCTAssertEqual(pausedStatus.text, "Czuwanie wstrzymane")
        XCTAssertEqual(pausedStatus.symbol, "mic.slash.fill")
    }

    // MARK: - Post-audit regression tests (B1, B2, Important #5, Minor items)

    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            let alreadyOpen = lock.withLock { opened }
            if alreadyOpen { return }
            await withCheckedContinuation { cont in
                let resumeNow = lock.withLock { () -> Bool in
                    if opened { return true }
                    waiters.append(cont)
                    return false
                }
                if resumeNow { cont.resume() }
            }
        }

        func open() {
            let list = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                opened = true
                defer { waiters = [] }
                return waiters
            }
            for cont in list { cont.resume() }
        }
    }

    @MainActor
    private final class ThrowingSleeper {
        private(set) var scheduledDurations: [TimeInterval] = []
        private var waiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []

        var activeCount: Int { waiters.count }

        func sleep(_ seconds: TimeInterval) async throws {
            scheduledDurations.append(seconds)
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    waiters.append((id, cont))
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancel(id: id)
                }
            }
        }

        private func cancel(id: UUID) {
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let entry = waiters.remove(at: index)
                entry.cont.resume(throwing: CancellationError())
            }
        }

        func fireNext() {
            guard !waiters.isEmpty else { return }
            let entry = waiters.removeFirst()
            entry.cont.resume()
        }
    }

    /// Work that hops between threads needs more than one `Task.yield()` on a busy Mac: waits for what it leads to, at most 10 s.
    private func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
    }

    func testB1DownloadPausesTimeoutSurvivesHideAndStartsFresh60sLimitAfterCompletion() async throws {
        let downloadStarted = AsyncGate()
        let finishDownload = AsyncGate()
        let downloadCancelled = FlagBox()
        let installed = FlagBox()

        let h = makeHarness(
            modelInstalled: false,
            modelReady: false,
            downloader: { _, _, progress in
                progress(0.25)
                downloadStarted.open()
                await withTaskCancellationHandler {
                    await finishDownload.wait()
                } onCancel: {
                    downloadCancelled.set()
                }
                try Task.checkCancellation()
                progress(0.75)
                installed.set()
            },
            loader: { _, _ in { _, _ in .text("") } }
        )
        defer {
            finishDownload.open()
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        let timeoutSleeper = ThrowingSleeper()
        h.panel.confirmationTimeout = 60
        h.panel.sleepForConfirmationTimeout = { try await timeoutSleeper.sleep($0) }

        h.standbyCoordinator.requestStandby(true)
        await until { timeoutSleeper.scheduledDurations == [60] }
        let card = try XCTUnwrap(h.panel.model.standbyConsentCard)
        XCTAssertEqual(timeoutSleeper.scheduledDurations, [60], "initial card has 60 s timeout")

        // Click "Pobierz model" -> 60 s timeout MUST be cancelled while downloading!
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(card.id, .downloadModel)
        await downloadStarted.wait()
        await until { timeoutSleeper.activeCount == 0 }
        XCTAssertEqual(timeoutSleeper.activeCount, 0, "60 s timeout must pause during download")
        XCTAssertFalse(downloadCancelled.isSet)

        // Hide the bar while downloading -> download continues, and no question is left open behind the hidden bar.
        h.panel.hide()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(downloadCancelled.isSet, "hiding the bar must NOT cancel model download")
        XCTAssertFalse(h.panel.hasPendingStandbyConsent)
        XCTAssertFalse(h.panel.hasPendingConfirmation, "the shortcut must be free to listen while the model downloads")

        // Reopen the bar -> the field, not the card. "Turn on standby" brings the card back with the progress.
        h.panel.show()
        XCTAssertTrue(h.panel.isVisible)
        XCTAssertFalse(h.panel.hasPendingStandbyConsent)
        h.standbyCoordinator.requestStandby(true)
        XCTAssertTrue(h.panel.hasPendingStandbyConsent)
        if case .downloading = h.panel.model.standbyConsentCard?.modelStatus {
            // Expected
        } else {
            XCTFail("expected .downloading on reopened card, got \(String(describing: h.panel.model.standbyConsentCard?.modelStatus))")
        }

        // Complete download -> card updates to .ready ("Włącz"), does NOT auto-enable, and schedules a FRESH 60 s limit!
        finishDownload.open()
        await h.store.waitForParakeetStandbyPreparation()
        await until { h.panel.model.standbyConsentCard?.modelStatus == .ready && timeoutSleeper.scheduledDurations == [60, 60] }
        XCTAssertEqual(h.panel.model.standbyConsentCard?.modelStatus, .ready)
        XCTAssertEqual(h.micCounter.openCount, 0, "must never auto-enable after download completes")
        XCTAssertFalse(h.uiState.isEnabled)
        XCTAssertEqual(timeoutSleeper.scheduledDurations, [60, 60], "fresh 60 s timeout must start after download completes")

        // Firing the fresh 60 s timeout dismisses the card without enabling standby.
        await until { timeoutSleeper.activeCount > 0 }
        timeoutSleeper.fireNext()
        await until { !h.panel.hasPendingStandbyConsent }
        XCTAssertFalse(h.panel.hasPendingStandbyConsent)
        XCTAssertEqual(h.micCounter.openCount, 0)
    }

    func testB1NotNowAndShutdownCancelRunningDownload() async throws {
        // 1. "Nie teraz" cancels a running download.
        let started1 = AsyncGate()
        let release1 = AsyncGate()
        let cancelled1 = FlagBox()
        let h1 = makeHarness(
            modelInstalled: false,
            modelReady: false,
            downloader: { _, _, progress in
                progress(0.2)
                started1.open()
                await withTaskCancellationHandler {
                    await release1.wait()
                } onCancel: {
                    cancelled1.set()
                    release1.open()
                }
                try Task.checkCancellation()
            }
        )
        defer {
            release1.open()
            h1.panel.hide()
            h1.defaults.removePersistentDomain(forName: h1.suite)
        }
        h1.standbyCoordinator.requestStandby(true)
        let card1 = try XCTUnwrap(h1.panel.model.standbyConsentCard)
        h1.advanceClock(0.5)
        h1.panel.model.onStandbyConsentAnswer(card1.id, .downloadModel)
        await started1.wait()
        h1.panel.model.onStandbyConsentAnswer(card1.id, .notNow)
        await h1.store.waitForParakeetStandbyPreparation()
        XCTAssertTrue(cancelled1.isSet, "'Not now' must cancel the running download")

        // 2. App termination (`shutdown()`) cancels a running download even if the bar was hidden.
        let started2 = AsyncGate()
        let release2 = AsyncGate()
        let cancelled2 = FlagBox()
        let h2 = makeHarness(
            modelInstalled: false,
            modelReady: false,
            downloader: { _, _, progress in
                progress(0.2)
                started2.open()
                await withTaskCancellationHandler {
                    await release2.wait()
                } onCancel: {
                    cancelled2.set()
                    release2.open()
                }
                try Task.checkCancellation()
            }
        )
        defer {
            release2.open()
            h2.panel.hide()
            h2.defaults.removePersistentDomain(forName: h2.suite)
        }
        h2.standbyCoordinator.requestStandby(true)
        let card2 = try XCTUnwrap(h2.panel.model.standbyConsentCard)
        h2.advanceClock(0.5)
        h2.panel.model.onStandbyConsentAnswer(card2.id, .downloadModel)
        await started2.wait()
        h2.panel.hide()
        XCTAssertFalse(cancelled2.isSet)
        h2.standbyCoordinator.shutdown()
        await h2.store.waitForParakeetStandbyPreparation()
        XCTAssertTrue(cancelled2.isSet, "app shutdown must cancel the running download")
    }

    func testB1DownloadFailureShowsReasonViaPublisherValueAndRetriesSuccessfully() async throws {
        usePolishInterface()
        let attemptsLock = NSLock()
        var attempts = 0
        let h = makeHarness(
            modelInstalled: false,
            modelReady: false,
            downloader: { _, _, progress in
                let attempt = attemptsLock.withLock { () -> Int in
                    attempts += 1
                    return attempts
                }
                progress(0.1)
                if attempt == 1 {
                    throw URLError(.notConnectedToInternet)
                }
                progress(0.9)
            },
            loader: { _, _ in { _, _ in .text("") } }
        )
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        h.standbyCoordinator.requestStandby(true)
        let card = try XCTUnwrap(h.panel.model.standbyConsentCard)
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(card.id, .downloadModel)
        await h.store.waitForParakeetStandbyPreparation()

        // Card MUST reflect `.failed(offlineMessage)` immediately (via publisher value, never stuck at downloading 0%).
        XCTAssertEqual(
            h.panel.model.standbyConsentCard?.modelStatus,
            .failed(L10n.tr("voice.model.failed.offline")),
            "card must show the failure reason rather than staying stuck at downloading"
        )
        XCTAssertEqual(h.micCounter.openCount, 0)

        // Clicking retry (.downloadModel) restarts download and reaches .ready without auto-enabling.
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(card.id, .downloadModel)
        await h.store.waitForParakeetStandbyPreparation()
        XCTAssertEqual(h.panel.model.standbyConsentCard?.modelStatus, .ready)
        XCTAssertEqual(h.micCounter.openCount, 0)
    }

    func testB2QuestionAppearingAndDisappearingMidUtteranceDiscardsResultEvenWhenBothTokensNil() async throws {
        let decodeEntered = AsyncGate()
        let releaseDecode = AsyncGate()
        let callCountLock = NSLock()
        var decodeCall = 0

        let h = makeHarness(modelInstalled: true, modelReady: false)
        // Use a custom store whose second decode (full utterance) pauses mid-flight so a question can appear & vanish.
        let customStore = VoiceModelStore(
            selection: .parakeetV3,
            parakeetDecoder: { _, _ in
                let idx = callCountLock.withLock { () -> Int in
                    decodeCall += 1
                    return decodeCall
                }
                if idx == 1 {
                    return .text("Hej Hyperglide nie")
                }
                decodeEntered.open()
                await releaseDecode.wait()
                return .text("Hej Hyperglide nie")
            },
            isDownloaded: { _, _ in true },
            perf: PerfTrace(isEnabled: { false }),
            observeMemoryPressure: false
        )
        let micCounter = MicCounter()
        let clockBox = ClockBox(100.0)
        h.panel.uptime = { clockBox.now }
        h.panel.currentInputEvent = { [weak self] in self?.clickEvent(at: clockBox.now) }
        let micCoord = MicrophoneCoordinator(
            voiceModel: customStore,
            localeIdentifier: "pl-PL",
            environment: MicrophoneCoordinatorEnvironment(
                openMicrophone: { uid, sink, stillWanted in try micCounter.open(uid: uid, sink: sink, stillWanted: stillWanted) },
                microphoneAllowed: { true },
                hasInputDevice: { _ in true },
                readLivePresence: { LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false) },
                scheduleHardware: { $0() },
                now: { clockBox.now },
                sleep: { _ in },
                replyCooldownSeconds: 0.5,
                deliverActivitySynchronously: true,
                observeSystemAudioDevices: false
            )
        )
        var submitted: [String] = []
        let standbyCoord = StandbyCoordinator(
            settings: h.settings,
            voiceModel: customStore,
            microphoneCoordinator: micCoord,
            panel: h.panel,
            microphoneAuthorizationStatus: { .authorized },
            requestMicrophonePermission: { .authorized },
            submitCommand: { submitted.append($0) }
        )
        defer {
            releaseDecode.open()
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        // Enable standby.
        standbyCoord.requestStandby(true)
        let cardID = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        clockBox.advance(0.5)
        h.panel.model.onStandbyConsentAnswer(cardID, .turnOn)
        let mic = try XCTUnwrap(micCounter.latestMic)

        // Start speaking while NO question is open (token == nil).
        XCTAssertNil(h.panel.currentQuestionToken())
        let countBefore = h.panel.questionChangeCounter
        mic.feed(Self.silence(seconds: 0.2))
        mic.feed(Self.speech(seconds: 1.6))
        await micCoord.standbySession.waitForActiveDecode()

        // Feed silence so final command decode begins and pauses at `decodeEntered`.
        mic.feed(Self.silence(seconds: 0.7))
        await decodeEntered.wait()

        // While the utterance is decoding: a question appears AND is dismissed before decode finishes!
        let confirmTask = Task { await h.panel.agentConfirm("Wysłać wiadomość?") }
        await until { h.panel.currentQuestionToken() != nil }
        XCTAssertNotNil(h.panel.currentQuestionToken())
        h.panel.debugDeclineConfirmation()
        _ = await confirmTask.value
        XCTAssertNil(h.panel.currentQuestionToken(), "end token is nil again")
        XCTAssertNotEqual(h.panel.questionChangeCounter, countBefore, "question counter must have incremented")

        // Resume decode -> BOTH start and end tokens are nil, yet counter changed -> MUST be discarded!
        releaseDecode.open()
        await micCoord.standbySession.waitForActiveDecode()
        XCTAssertTrue(submitted.isEmpty, "B2: utterance spanning a transient question must be discarded even when both tokens are nil")
    }

    func testImportant5AnnouncementWaitsForRealOpenAndPermissionRequestedOnlyOnTurnOnClick() async throws {
        usePolishInterface()

        // Part A: Missing permission (.notDetermined) -> NOT requested when showing card or clicking "Not now";
        // requested ONLY on "Turn on"; when denied, mic stays closed, "On standby" is NEVER announced, explicit reason IS shown.
        var permissionRequests = 0
        var allowedNow = false
        let hDenied = makeHarness(
            microphoneAllowed: { allowedNow },
            microphoneAuthorizationStatus: { .notDetermined },
            requestMicrophonePermission: {
                permissionRequests += 1
                allowedNow = false
                return .denied
            }
        )
        defer {
            hDenied.panel.hide()
            hDenied.defaults.removePersistentDomain(forName: hDenied.suite)
        }

        hDenied.standbyCoordinator.requestStandby(true)
        XCTAssertEqual(permissionRequests, 0, "must NOT ask for mic permission before 'Turn on' is clicked")
        let card1 = try XCTUnwrap(hDenied.panel.model.standbyConsentCard)
        hDenied.panel.model.onStandbyConsentAnswer(card1.id, .notNow)
        XCTAssertEqual(permissionRequests, 0, "'Not now' must NOT ask for mic permission")

        // Re-open card and click "Włącz" -> NOW permission is requested; user denies -> explicit reason, NO "Czuwam" announcement!
        hDenied.standbyCoordinator.requestStandby(true)
        let card2 = try XCTUnwrap(hDenied.panel.model.standbyConsentCard)
        hDenied.advanceClock(0.5)
        hDenied.panel.model.onStandbyConsentAnswer(card2.id, .turnOn)
        await until { permissionRequests > 0 }
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(permissionRequests, 1, "clicking 'Turn on' must request microphone permission")
        XCTAssertEqual(hDenied.micCounter.openCount, 0)
        XCTAssertFalse(hDenied.announcements().contains(L10n.tr("standby.announce.on")),
                       "must NEVER announce 'microphone is open' when permission was denied")
        XCTAssertFalse(hDenied.notices().contains(L10n.tr("standby.turned_on")),
                       "must NEVER show 'On standby' notice when microphone did not open")
        let expectedReason = L10n.format("menu.standby.paused", L10n.tr("standby.reason.no_permission"))
        XCTAssertTrue(hDenied.notices().contains(expectedReason), "must report missing permission explicitly")

        // Part B: Async hardware open -> "Czuwam. Mikrofon jest otwarty." fires ONLY once hardware actually opens!
        let hwLock = NSLock()
        var pendingHardware: [@Sendable () -> Void] = []
        let hAsync = makeHarness(
            scheduleHardware: { block in hwLock.withLock { pendingHardware.append(block) } }
        )
        defer {
            hAsync.panel.hide()
            hAsync.defaults.removePersistentDomain(forName: hAsync.suite)
        }
        hAsync.standbyCoordinator.requestStandby(true)
        let card3 = try XCTUnwrap(hAsync.panel.model.standbyConsentCard)
        hAsync.advanceClock(0.5)
        hAsync.panel.model.onStandbyConsentAnswer(card3.id, .turnOn)

        // Hardware hasn't opened yet!
        XCTAssertFalse(hAsync.micCoordinator.isStandbyMicrophoneOpen)
        XCTAssertFalse(hAsync.announcements().contains(L10n.tr("standby.announce.on")),
                       "must not announce open before hardware actually opens")
        XCTAssertFalse(hAsync.notices().contains(L10n.tr("standby.turned_on")),
                       "must not show turned-on notice before hardware actually opens")

        // Now hardware open completes -> NOW announcement and notice fire!
        let blocks = hwLock.withLock { () -> [@Sendable () -> Void] in
            defer { pendingHardware = [] }
            return pendingHardware
        }
        for block in blocks { block() }
        XCTAssertTrue(hAsync.micCoordinator.isStandbyMicrophoneOpen)
        XCTAssertTrue(hAsync.announcements().contains(L10n.tr("standby.announce.on")))
        XCTAssertTrue(hAsync.notices().contains(L10n.tr("standby.turned_on")))
    }

    func testMinorTurnOnStandbyWhileAnotherQuestionIsOpenExplainsWhyNothingHappened() async {
        usePolishInterface()
        let h = makeHarness()
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        let confirmTask = Task { await h.panel.agentConfirm("Usunąć plik?") }
        await until { h.panel.currentQuestionToken() != nil }

        h.standbyCoordinator.requestStandby(true)
        XCTAssertFalse(h.panel.hasPendingStandbyConsent, "must not replace an open confirmation card")
        XCTAssertEqual(h.notices().last, L10n.tr("standby.card.another_question_open"))
        XCTAssertEqual(h.announcements().last, L10n.tr("standby.card.another_question_open"))

        h.panel.debugDeclineConfirmation()
        _ = await confirmTask.value
    }

    func testPoint10LimitHandoverCardWiredAsOpenQuestionForStandbyVoice() async throws {
        usePolishInterface()
        let transcripts = TranscriptBox()
        let h = makeHarness(transcripts: transcripts)
        defer {
            h.panel.hide()
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        // Enable standby.
        h.standbyCoordinator.requestStandby(true)
        let cardID = try XCTUnwrap(h.panel.model.standbyConsentCard?.id)
        h.advanceClock(0.5)
        h.panel.model.onStandbyConsentAnswer(cardID, .turnOn)
        let mic = try XCTUnwrap(h.micCounter.latestMic)

        // Open a plan-limit handover card (ticket 05).
        let offer = HandoverOffer(
            limitedProvider: .claude,
            resetsAt: Date().addingTimeInterval(3600),
            resetDateIsTrusted: true,
            successor: HandoverSuccessor(
                providerID: "codex",
                modelID: "codex/gpt-5.4",
                providerName: "Codex",
                modelDisplayName: "GPT-5.4"
            ),
            payload: HandoverPayloadSummary(includesStepLog: true, mayIncludeScreenshot: false),
            isMidTask: true,
            readiness: .ready
        )
        let handoverTask = Task { await h.panel.agentAskHandover(offer) }
        await until { h.panel.currentQuestionToken() != nil }
        let token = try XCTUnwrap(h.panel.currentQuestionToken())
        XCTAssertEqual(token.kind, .limitHandover, "limit handover card must be exposed as .limitHandover open question")

        // 1. "Hej Hyperglide, tak" -> shows "Zatwierdź kliknięciem", card stays open, NOTHING sent!
        transcripts.enqueue(.text("Hej Hyperglide tak"), .text("Hej Hyperglide tak"))
        mic.feed(Self.silence(seconds: 0.2))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()

        XCTAssertEqual(h.panel.currentQuestionToken(), token, "handover card must remain open after 'tak'")
        XCTAssertEqual(h.panel.model.handoverNotice, .approveByClick, "must display 'Approve with a click'")
        XCTAssertTrue(h.submitted().isEmpty, "nothing may reach submitCommand or local commands")

        // 2. Even a local command ("Hej Hyperglide, otwórz ustawienia") must NOT leave to local commands!
        h.panel.model.handoverNotice = .none
        transcripts.enqueue(.text("Hej Hyperglide otwórz ustawienia"), .text("Hej Hyperglide otwórz ustawienia"))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()

        XCTAssertEqual(h.panel.currentQuestionToken(), token, "local command phrase must not dismiss or bypass handover card")
        XCTAssertEqual(h.panel.model.handoverNotice, .approveByClick)
        XCTAssertTrue(h.submitted().isEmpty)

        // 3. "Hej Hyperglide, nie" -> declines the limit handover card as .stop, sends NOTHING!
        transcripts.enqueue(.text("Hej Hyperglide nie"), .text("Hej Hyperglide nie"))
        mic.feed(Self.speech(seconds: 1.6))
        await h.micCoordinator.standbySession.waitForActiveDecode()
        mic.feed(Self.silence(seconds: 0.7))
        await h.micCoordinator.standbySession.waitForActiveDecode()

        let choice = await handoverTask.value
        XCTAssertEqual(choice, .stop, "'Hej Hyperglide, nie' must decline the limit handover card")
        XCTAssertNil(h.panel.currentQuestionToken())
        XCTAssertTrue(h.submitted().isEmpty)
    }
}
