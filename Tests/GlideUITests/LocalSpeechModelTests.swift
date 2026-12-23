import AVFoundation
import Combine
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
final class LocalSpeechModelTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var root: URL!

    override func setUp() async throws {
        suite = "app.glide.tests.asr-\(UUID())"
        defaults = InMemoryDefaults(suiteName: suite)!
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: root.path) { try? FileManager.default.removeItem(at: root) }
    }

    func testOlderSelectionsAndLocaleSupportSurviveAnUpgrade() {
        defaults.set("best", forKey: "voiceAccuracy")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.voiceAccuracy, .best)
        XCTAssertTrue(settings.localPushToTalk)
        XCTAssertFalse(settings.localPushToTalkWasChosen)
        settings.voiceLocale = "pl-PL"
        XCTAssertEqual(settings.voiceModelLanguage, "pl")
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let restored = AppSettings(defaults: defaults)
        XCTAssertEqual(restored.voiceAccuracy, .parakeetV3)
        XCTAssertTrue(restored.localPushToTalk)
        XCTAssertEqual(restored.voiceModelLanguage, "pl")
        restored.voiceLocale = "uk-UA"
        XCTAssertEqual(restored.voiceModelLanguage, "uk")
        restored.voiceLocale = "ja-JP"
        XCTAssertNil(restored.voiceModelLanguage)
        restored.voiceAccuracy = .best
        XCTAssertEqual(restored.voiceModelLanguage, "ja")
        restored.voiceAccuracy = .appleOnly
        XCTAssertNil(restored.voiceModelLanguage)
        XCTAssertEqual(VoiceModelLanguages.parakeet.count, 25)
        XCTAssertNotEqual(VoiceModelStore.directory(for: .best), VoiceModelStore.directory(for: .parakeetV3))
    }

    func testASavedChoiceForHoldsOutranksTheNewDefault() {
        XCTAssertTrue(AppSettings(defaults: defaults).localPushToTalk)
        XCTAssertNil(defaults.object(forKey: "localPushToTalk"), "reading the default saves nothing")
        for choice in [false, true] {
            defaults.set(choice, forKey: "localPushToTalk")
            let settings = AppSettings(defaults: defaults)
            XCTAssertEqual(settings.localPushToTalk, choice)
            XCTAssertTrue(settings.localPushToTalkWasChosen)
        }
        defaults.removeObject(forKey: "localPushToTalk")
        let settings = AppSettings(defaults: defaults)
        settings.localPushToTalk = false
        XCTAssertTrue(settings.localPushToTalkWasChosen)
        XCTAssertFalse(AppSettings(defaults: defaults).localPushToTalk)
    }

    func testPrepareCannotDownloadByItselfAndCancellationDoesNotRaceSelection() async {
        let store = VoiceModelStore(root: root, perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }))
        for choice in [VoiceAccuracy.best, .parakeetV3] {
            store.select(choice)
            store.prepare()
            XCTAssertEqual(store.state, .notDownloaded)
            XCTAssertFalse(store.isReady)
            store.prepare(allowDownload: true)
            XCTAssertEqual(store.state, .downloading(0))
            store.prepare()
            store.cancelPreparation()
            store.select(.appleOnly)
            store.prepare(allowDownload: true)
            await Task.yield()
            XCTAssertFalse(store.state.isBusy)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
            let outcome = await store.transcribe([0], language: "pl")
            XCTAssertEqual(outcome, .notReady)
        }
    }

    func testPartialDirectoryNeverCountsAsInstalled() throws {
        for kind in [VoiceAccuracy.best, .parakeetV3] {
            let folder = VoiceModelStore.directory(for: kind, root: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent(".glide-download-complete"))
            try Data().write(to: folder.appendingPathComponent("encoder.partial"))
            XCTAssertFalse(VoiceModelStore.downloaded(kind, root: root))
        }
    }

    func testLocalHoldWithNoModelRefusesBeforeAnyPermissionOrAppleRequest() async {
        let store = VoiceModelStore(root: root, perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }))
        let settings = AppSettings(defaults: defaults)
        settings.voiceLocale = "pl-PL"
        settings.localPushToTalk = true
        settings.voiceAccuracy = .parakeetV3
        let speech = SpeechListener(settings: settings, voiceModel: store)
        do {
            try await speech.start(mode: .pushToTalk)
            XCTFail("No fallback to Apple is allowed")
        } catch SpeechListenerError.localModelNotReady {
            XCTAssertFalse(speech.isListening)
            XCTAssertFalse(store.capturing)
        } catch { XCTFail("Unexpected error \(error)") }
    }

    func testMicrophoneTestNeverRunsARecognizedCommand() {
        usePolishInterface()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.model = "sonnet"
        settings.effort = "low"
        let result = MicrophoneCheck.summary(.text("Ustaw poziom rozumowania na wysoki"), settings: settings)
        XCTAssertTrue(result.contains("wysoki"))
        XCTAssertTrue(result.contains("Tylko test"))
        XCTAssertTrue(MicrophoneCheck.summary(.text("Rozpocznij nagrywanie"), settings: settings).contains("potwierdzenia"))
        XCTAssertEqual(settings.selectedEffort, "low")
        XCTAssertTrue(MicrophoneCheck.summary(.timedOut, settings: settings).contains("Sygnał dociera"))
        let check = MicrophoneCheck()
        let store = VoiceModelStore(root: root, perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }))
        store.capturing = true
        check.start(settings: settings, model: store)
        XCTAssertEqual(check.phase, .idle)
        XCTAssertTrue(check.message.isEmpty)
    }

    func testAQuietFirstChannelDoesNotHideSpeechOnTheSecondInput() throws {
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                      channels: 2, interleaved: interleaved))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 6400))
            pcm.frameLength = 6400
            let data = try XCTUnwrap(pcm.floatChannelData)
            for i in 0..<6400 {
                data[0][i * pcm.stride] = 0
                data[1][i * pcm.stride] = i < 1600 ? 0 : 0.3 * sin(Float(i) * 0.12)
            }
            let recorder = UtteranceRecorder()
            let sink = SpeechAudioSink(recorder: recorder, levelHandler: { _ in })
            sink.consume(pcm)
            XCTAssertTrue(sink.hasMeaningfulSpeech)
            let audio = try XCTUnwrap(recorder.takeUtterance())
            XCTAssertGreaterThan(audio.max() ?? 0, 0.03)
        }
    }

    func testSwitchingBetweenDownloadedModelsKeepsBothLoadedAndRecordsSwitchLatency() async throws {
        let traceFile = root.appendingPathComponent("perf.jsonl")
        let perf = PerfTrace(file: traceFile, isEnabled: { true })
        let counts = LockedCounts()
        let store = VoiceModelStore(
            selection: .best,
            root: root,
            loader: { kind, _ in
                counts.increment(kind)
                return { _, _ in .text("wynik-\(kind.rawValue)") }
            },
            isDownloaded: { kind, _ in kind != .appleOnly },
            perf: perf,
            observeMemoryPressure: false
        )

        XCTAssertEqual(store.state, .notLoaded)
        store.prepare()
        await store.waitForPreparation()
        XCTAssertEqual(store.state, .ready)
        XCTAssertTrue(store.isReady)
        XCTAssertEqual(counts.count(for: .best), 1)
        let cohereResult = await store.transcribe([0.1, 0.2], language: "pl")
        XCTAssertEqual(cohereResult, .text("wynik-best"))

        store.select(.parakeetV3)
        XCTAssertEqual(store.state, .notLoaded, "unloaded model must not report ready before preparation")
        XCTAssertFalse(store.isReady)
        store.prepare()
        await store.waitForPreparation()
        XCTAssertEqual(store.state, .ready)
        XCTAssertTrue(store.isReady)
        XCTAssertEqual(counts.count(for: .parakeetV3), 1)
        let parakeetResult = await store.transcribe([0.1, 0.2], language: "pl")
        XCTAssertEqual(parakeetResult, .text("wynik-parakeetV3"))

        store.select(.best)
        XCTAssertEqual(store.state, .ready, "cached model must be immediately ready without reloading")
        XCTAssertTrue(store.isReady)
        store.prepare()
        await store.waitForPreparation()
        XCTAssertEqual(counts.count(for: .best), 1)
        XCTAssertEqual(counts.count(for: .parakeetV3), 1)
        let cachedResult = await store.transcribe([0.1, 0.2], language: "pl")
        XCTAssertEqual(cachedResult, .text("wynik-best"))

        perf.flush()
        let logText = try String(contentsOf: traceFile, encoding: .utf8)
        let rows = try logText.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        let switches = rows.filter { $0["voiceModelSwitchMs"] != nil }
        XCTAssertEqual(switches.count, 2, "both the cold switch to Parakeet and the warm switch back to Cohere must record voiceModelSwitchMs")
    }

    func testMemoryPressureAndAppleOnlyEvictInactiveModelsAndUpdateStateTruthfully() async throws {
        let counts = LockedCounts()
        var firePressure: (@MainActor () -> Void)?
        var cancelledPressureObserver = false
        var store: VoiceModelStore? = VoiceModelStore(
            selection: .best,
            root: root,
            loader: { kind, _ in
                counts.increment(kind)
                return { _, _ in .text("wynik-\(kind.rawValue)") }
            },
            isDownloaded: { kind, _ in kind != .appleOnly },
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            memoryPressureObserver: { handler in
                firePressure = handler
                return { cancelledPressureObserver = true }
            }
        )
        do {
            let activeStore = try XCTUnwrap(store)

            activeStore.prepare()
            await activeStore.waitForPreparation()
            activeStore.select(.parakeetV3)
            activeStore.prepare()
            await activeStore.waitForPreparation()

            XCTAssertTrue(activeStore.isLoaded(.best))
            XCTAssertTrue(activeStore.isLoaded(.parakeetV3))
            XCTAssertEqual(VoiceModelChoiceRow.status(for: .parakeetV3, store: activeStore), .ready)
            XCTAssertEqual(VoiceModelChoiceRow.status(for: .best, store: activeStore), .ready)

            // System memory pressure drops inactive (.best), keeps active (.parakeetV3).
            firePressure?()
            XCTAssertFalse(activeStore.isLoaded(.best))
            XCTAssertTrue(activeStore.isLoaded(.parakeetV3))
            XCTAssertEqual(activeStore.state, .ready)
            XCTAssertTrue(activeStore.isReady)

            // Switching back to evicted .best must report .notLoaded and reload once prepared.
            activeStore.select(.best)
            XCTAssertEqual(activeStore.state, .notLoaded)
            XCTAssertFalse(activeStore.isReady)
            XCTAssertEqual(VoiceModelChoiceRow.status(for: .best, store: activeStore), .notLoaded)
            activeStore.prepare()
            await activeStore.waitForPreparation()
            XCTAssertEqual(counts.count(for: .best), 2)
            XCTAssertEqual(activeStore.state, .ready)

            // Selecting Apple Only releases all cached models.
            activeStore.select(.appleOnly)
            XCTAssertFalse(activeStore.isLoaded(.best))
            XCTAssertFalse(activeStore.isLoaded(.parakeetV3))
            XCTAssertFalse(activeStore.isReady)
        }

        store = nil
        XCTAssertTrue(cancelledPressureObserver)
    }

    // MARK: Apple Speech consent (R6)

    private let appleSpeechConsentKey = "appleSpeechConsent"

    private func savedPreferences() -> [String: Any] { defaults.persistentDomain(forName: suite) ?? [:] }

    func testAFreshProfileHasNoAppleSpeechConsentAndReadingSavesNothing() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        XCTAssertNil(defaults.object(forKey: appleSpeechConsentKey), "reading the default saves nothing")
        XCTAssertTrue(savedPreferences().isEmpty)
    }

    func testAnOlderProfileWithAppleChosenAndSetUpIsNoConsent() {
        // An older profile: set up, AI active, Apple chosen as the engine and for holds, a language picked. macOS
        // microphone and Speech Recognition permissions are not preferences: settings never read them.
        defaults.set(true, forKey: "hasCompletedOnboarding")
        defaults.set("activated", forKey: "aiActivationState")
        defaults.set("appleOnly", forKey: "voiceAccuracy")
        defaults.set(false, forKey: "localPushToTalk")
        defaults.set(true, forKey: "pushToTalk")
        defaults.set("pl-PL", forKey: "voiceLocale")
        let before = savedPreferences().keys.sorted()
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.voiceAccuracy, .appleOnly)
        XCTAssertFalse(settings.localPushToTalk)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided, "no answer is derived from older choices")
        XCTAssertEqual(savedPreferences().keys.sorted(), before, "nothing is written on launch")
    }

    func testOnlyAnExactSavedGrantGrants() {
        let unreadable: [Any] = ["Granted", "granted ", "yes", "1", "", true, 1, Data("granted".utf8), ["granted"]]
        for value in unreadable {
            defaults.set(value, forKey: appleSpeechConsentKey)
            XCTAssertEqual(AppSettings(defaults: defaults).appleSpeechConsent, .undecided, "\(value)")
        }
        defaults.set("denied", forKey: appleSpeechConsentKey)
        XCTAssertEqual(AppSettings(defaults: defaults).appleSpeechConsent, .denied)
        defaults.set("granted", forKey: appleSpeechConsentKey)
        XCTAssertEqual(AppSettings(defaults: defaults).appleSpeechConsent, .granted)
    }

    func testRefusalAndRevocationTakeEffectAtOnceAndPublishOnlyChanges() {
        let settings = AppSettings(defaults: defaults)
        var published: [AppleSpeechConsent] = []
        let subscription = settings.$appleSpeechConsent.dropFirst().sink { published.append($0) }
        defer { subscription.cancel() }

        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(settings.appleSpeechConsent, .denied)
        XCTAssertEqual(published, [.denied], "a refusal is delivered synchronously")
        settings.setAppleSpeechConsent(.granted)
        settings.setAppleSpeechConsent(.granted)
        XCTAssertEqual(published, [.denied, .granted], "the same answer again publishes nothing")
        settings.setAppleSpeechConsent(.denied)
        XCTAssertEqual(settings.appleSpeechConsent, .denied)
        XCTAssertEqual(published, [.denied, .granted, .denied], "a revocation is delivered before the call returns")
        XCTAssertEqual(AppSettings(defaults: defaults).appleSpeechConsent, .denied, "a revocation survives a restart")
    }

    func testAGrantSurvivesARestartAndChangesNoOtherSetting() {
        let settings = AppSettings(defaults: defaults)
        settings.setAppleSpeechConsent(.granted)
        XCTAssertEqual(Set(savedPreferences().keys), [appleSpeechConsentKey], "only the consent is saved")
        let restored = AppSettings(defaults: defaults)
        XCTAssertEqual(restored.appleSpeechConsent, .granted)
        XCTAssertTrue(restored.localPushToTalk)
        XCTAssertFalse(restored.localPushToTalkWasChosen)
        XCTAssertEqual(restored.voiceAccuracy, .parakeetV3)
        XCTAssertFalse(restored.isAIActivated)
        XCTAssertEqual(restored.hotKey, .controlOptionSpace)
        XCTAssertEqual(restored.conversationHotKey, .controlOptionD)
    }

    func testADraftCanNeitherGrantNorRevoke() {
        let live = AppSettings(defaults: defaults)
        live.setAppleSpeechConsent(.granted)
        let draft = AppSettings.makeInMemoryDraft(copying: live)
        XCTAssertEqual(draft.appleSpeechConsent, .undecided, "a draft holds no consent")
        draft.setAppleSpeechConsent(.denied)
        XCTAssertEqual(draft.appleSpeechConsent, .undecided)
        XCTAssertTrue(draft.restoreInMemoryDraft(from: live))
        XCTAssertEqual(draft.appleSpeechConsent, .undecided, "restoring a draft copies no consent")
        XCTAssertEqual(live.appleSpeechConsent, .granted, "the draft's refusal reaches no one")
        XCTAssertEqual(AppSettings(defaults: defaults).appleSpeechConsent, .granted)

        live.setAppleSpeechConsent(.undecided)
        AppSettings.makeInMemoryDraft(copying: live).setAppleSpeechConsent(.granted)
        XCTAssertEqual(live.appleSpeechConsent, .undecided)
        XCTAssertEqual(AppSettings(defaults: defaults).appleSpeechConsent, .undecided, "a draft's grant is never saved")
    }
}

private final class LockedCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [VoiceAccuracy: Int] = [:]

    func increment(_ kind: VoiceAccuracy) {
        lock.withLock { counts[kind, default: 0] += 1 }
    }

    func count(for kind: VoiceAccuracy) -> Int {
        lock.withLock { counts[kind, default: 0] }
    }
}
