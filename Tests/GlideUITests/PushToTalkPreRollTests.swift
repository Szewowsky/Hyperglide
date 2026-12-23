import AVFoundation
import GlideCore
import GlideTestSupport
import Speech
import XCTest
@testable import Glide

/// A held shortcut from key press to transcript, with a microphone fed from buffers and a stand-in decoder:
/// no audio device, permission prompt or Speech framework is touched.
@MainActor
final class PushToTalkPreRollTests: XCTestCase {
    private var rig: Rig!

    override func setUp() async throws { rig = try Rig() }

    override func tearDown() async throws {
        rig.cleanUp()
        rig = nil
    }

    // MARK: Tap, hold, release, Esc

    func testATapOpensTheBarAndLeavesNoRecording() async throws {
        XCTAssertEqual(rig.press(), [.scheduleHoldTimer(sessionID: 1)])
        rig.settle()
        let microphone = try XCTUnwrap(rig.microphones.first)
        XCTAssertFalse(microphone.isClosed, "audio is collected from the key press")
        microphone.feed(Self.speech(seconds: 0.1))
        XCTAssertGreaterThan(rig.recorder.utteranceSeconds, 0)

        XCTAssertEqual(rig.release(), [.cancelHoldTimer, .togglePanel])
        XCTAssertTrue(rig.recorder.isErased, "before the release returns")
        rig.settle()
        XCTAssertTrue(microphone.isClosed)
        microphone.feed(Self.speech(seconds: 0.1)) // A buffer that was still under way.
        XCTAssertTrue(rig.recorder.isErased)

        XCTAssertEqual(rig.thresholdElapses(session: 1), [], "a late timer does nothing")
        XCTAssertFalse(rig.speech.isListening)
        XCTAssertEqual(rig.decoded.count, 0)
        XCTAssertEqual(rig.heard, [])
    }

    /// Nothing may open an input ahead of a press, or keep one after it: the microphone indicator would show.
    func testNoInputIsOpenUnlessAKeyIsHeldOrAConversationRuns() async throws {
        rig.settle()
        XCTAssertEqual(rig.events, [], "at rest")

        _ = rig.press()
        rig.settle()
        XCTAssertEqual(rig.openInputs, 1)
        _ = rig.release()
        rig.settle()
        XCTAssertEqual(rig.openInputs, 0, "after a tap")

        try await rig.hold(Self.speech(seconds: 0.5))
        XCTAssertEqual(rig.openInputs, 1)
        _ = rig.release()
        await rig.waitForWords(1)
        rig.settle()
        XCTAssertEqual(rig.openInputs, 0, "after a hold")

        try await rig.hold(Self.speech(seconds: 0.5))
        _ = rig.escape()
        rig.settle()
        XCTAssertEqual(rig.openInputs, 0, "after Esc")

        rig.settings.setAppleSpeechConsent(.granted) // A conversation goes to Apple Speech: the user said yes (R6).
        try await rig.speech.start(mode: .continuous)
        XCTAssertEqual(rig.openInputs, 1)
        rig.speech.stop()
        rig.settle()
        XCTAssertEqual(rig.openInputs, 0, "after a conversation")
        XCTAssertEqual(rig.events, Array(repeating: ["open", "close"], count: 4).flatMap { $0 }, "nothing in between")
    }

    func testATapShorterThanTheMicrophoneStartNeverOpensIt() {
        let gate = DispatchSemaphore(value: 0)
        HeldMicrophone.queue.async { gate.wait() } // The audio system is busy.
        _ = rig.press()
        XCTAssertEqual(rig.release(), [.cancelHoldTimer, .togglePanel])
        gate.signal()
        rig.settle()
        XCTAssertEqual(rig.microphones.count, 0)
    }

    func testReleaseWhileTheMicrophoneIsStartingStopsItBeforeItRuns() {
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        rig.beforeOpen = { entered.signal(); gate.wait() }
        _ = rig.press()
        entered.wait()
        _ = rig.release()
        gate.signal()
        rig.settle()
        XCTAssertEqual(rig.microphones.count, 0, "the opener asks once more right before it starts the engine")
    }

    func testTwoQuickTapsCloseTheFirstMicrophoneBeforeOpeningTheSecond() {
        for session in 1...2 {
            XCTAssertEqual(rig.press(), [.scheduleHoldTimer(sessionID: UInt64(session))])
            rig.settle()
            XCTAssertEqual(rig.microphones.count, session)
            XCTAssertEqual(rig.release(), [.cancelHoldTimer, .togglePanel])
        }
        rig.settle()
        XCTAssertEqual(rig.events, ["open", "close", "open", "close"])
        XCTAssertTrue(rig.recorder.isErased)
    }

    func testATapThenAHoldSendsOnlyTheHold() async throws {
        _ = rig.press()
        rig.settle()
        rig.microphones[0].feed(Self.speech(seconds: 0.1, frequency: 900))
        _ = rig.release()
        let spoken = Self.speech(seconds: 0.6)
        try await rig.hold(spoken)
        _ = rig.release()
        await rig.waitForDecodes(1)
        XCTAssertEqual(rig.decoded.first, spoken)
    }

    func testEscapeBeforeTheThresholdErasesThePreRoll() {
        _ = rig.press()
        rig.settle()
        rig.microphones[0].feed(Self.speech(seconds: 0.1))
        XCTAssertEqual(rig.escape(), [.cancelHoldTimer])
        XCTAssertTrue(rig.recorder.isErased)
        rig.settle()
        XCTAssertTrue(rig.microphones[0].isClosed)
        XCTAssertEqual(rig.thresholdElapses(session: 1), [])
        XCTAssertEqual(rig.release(), [])
    }

    func testEscapeWhileRecordingSendsNothing() async throws {
        try await rig.hold(Self.speech(seconds: 0.5))
        XCTAssertTrue(rig.speech.isListening)
        XCTAssertEqual(rig.escape(), [.cancelListening(sessionID: 1)])
        XCTAssertFalse(rig.speech.isListening)
        XCTAssertTrue(rig.recorder.isErased)
        rig.settle()
        XCTAssertTrue(rig.microphones[0].isClosed)
        XCTAssertEqual(rig.release(), [])
        XCTAssertEqual(rig.decoded.count, 0)
    }

    func testReleaseWhileTheMicrophoneIsStillStartingCancels() async {
        let gate = DispatchSemaphore(value: 0)
        rig.beforeOpen = { gate.wait() }
        _ = rig.press()
        XCTAssertEqual(rig.thresholdElapses(session: 1), [.beginListening(sessionID: 1)])
        await Task.yield()
        XCTAssertEqual(rig.release(), [.cancelListening(sessionID: 1)])
        gate.signal()
        await rig.startTask?.value
        rig.settle()
        XCTAssertFalse(rig.speech.isListening)
        XCTAssertFalse(rig.store.capturing)
        XCTAssertNil(rig.startError)
        XCTAssertTrue(rig.microphones.allSatisfy(\.isClosed))
    }

    func testAStartThatFailsClosesTheMicrophone() async {
        _ = rig.press()
        rig.settle()
        XCTAssertEqual(rig.microphones.count, 1)
        rig.microphoneStatus = .denied // Switched off in System Settings since the key went down.
        _ = rig.thresholdElapses(session: 1)
        await rig.startTask?.value
        XCTAssertNotNil(rig.startError)
        rig.settle()
        XCTAssertTrue(rig.microphones[0].isClosed)
        XCTAssertTrue(rig.recorder.isErased)
        XCTAssertFalse(rig.store.capturing)
    }

    // MARK: The first sample

    func testSpeechFromTheFirstSampleReachesTheDecoderWhole() async throws {
        let spoken = Self.speech(seconds: 1.2)
        try await rig.hold(spoken)
        _ = rig.release()
        await rig.waitForDecodes(1)
        XCTAssertEqual(rig.decoded.first, spoken, "every sample from the first one on")
        await rig.waitForWords(1)
        XCTAssertEqual(rig.heard, ["gotowe"])
    }

    /// Recordings from the QA folder (when this Mac has it) and a synthetic one, read from WAV files.
    func testRecordedSpeechKeepsItsFirstSamples() async throws {
        let synthetic = rig.folder.appendingPathComponent("synthetic.wav")
        try Self.write(Self.speech(seconds: 1, rate: 48_000), rate: 48_000, to: synthetic)
        let qa = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/Glide/QA-20261218")
        let files = [synthetic, qa.appendingPathComponent("ptt.wav"), qa.appendingPathComponent("recorded/audio.wav")]
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        for (index, url) in files.enumerated() {
            let (samples, rate) = try Self.read(url, seconds: 20)
            // Trimmed to its first sound: speech at 0 ms after the press.
            let onset = samples.firstIndex { abs($0) > 0.02 } ?? 0
            let spoken = Array(samples[onset...])
            try await rig.hold(spoken, rate: rate)
            _ = rig.release()
            await rig.waitForDecodes(index + 1)
            let audio = try XCTUnwrap(rig.decoded.last)
            // The same moments of the file, picked without the app's resampler (48 kHz: every third sample).
            let reference = stride(from: 0, to: spoken.count, by: Int(rate / 16_000)).map { spoken[$0] }
            if rate == 16_000 { XCTAssertEqual(audio, reference, url.lastPathComponent) }
            let shift = Self.shift(of: audio, against: reference)
            XCTAssertLessThanOrEqual(abs(shift), 1, "\(url.lastPathComponent) starts \(shift) samples off")
            // The resampler holds back a few milliseconds of the end, never of the start.
            let missing = Double(spoken.count) / rate - Double(audio.count) / 16_000
            XCTAssertLessThan(missing, 0.02, url.lastPathComponent)
            print("K3 \(url.lastPathComponent): \(Int(rate)) Hz, \(audio.count) samples to the decoder, "
                  + "\(shift) missing at the start, \(String(format: "%.1f", missing * 1000)) ms held at the end")
        }
    }

    func testAShortWordSaidWithThePressStillCountsAsSpeech() async throws {
        // Loud from the first buffer on: there was no quiet moment to learn the room's level from.
        let spoken = Self.speech(seconds: 0.4, steady: true)
        try await rig.hold(spoken)
        _ = rig.release()
        await rig.waitForDecodes(1)
        XCTAssertEqual(rig.decoded.first, spoken)
    }

    func testALocalHoldTheModelCannotTranscribeSaysSoInsteadOfClosingSilently() async throws {
        rig.failure = .failed("decoder crashed")
        try await rig.hold(Self.speech(seconds: 1.2))
        _ = rig.release()
        await rig.waitForErrors(1)
        XCTAssertEqual(rig.errors, [SpeechListener.localFailureMessage])
        XCTAssertEqual(rig.heard, [], "nothing is sent")
        XCTAssertEqual(rig.appleRecognizers, 0, "the failure is not covered by another recipient")
        XCTAssertEqual(rig.speechPermissionRequests, 0)
    }

    func testALocalHoldWithNothingSaidStaysQuiet() async throws {
        rig.reply = { _ in "" }
        try await rig.hold(Self.speech(seconds: 1.2))
        _ = rig.release()
        await rig.waitForDecodes(1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rig.errors, [], "silence is not a failure")
        XCTAssertEqual(rig.heard, [])
    }

    func testAHoldLongerThanTheModelWindowIsSentInFull() async throws {
        rig.reply = { "część \(Int((Double($0.count) / 16_000).rounded()))" }
        try await rig.hold(Self.speech(seconds: 26))
        await rig.waitForDecodes(1) // The first part is transcribed during the hold.
        rig.microphones[0].feed(Self.speech(seconds: 12))
        XCTAssertEqual(rig.release(), [.commitListening(sessionID: 1)])
        await rig.waitForWords(1)
        XCTAssertEqual(rig.heard, ["część 26 część 12"], "one instruction, nothing missing")
    }

    // MARK: Cost

    func testALocalHoldMakesNoAppleRecognizerAndOneBuffer() async throws {
        for index in 1...5 {
            try await rig.hold(Self.speech(seconds: 0.5))
            _ = rig.release()
            await rig.waitForWords(index)
        }
        rig.settle()
        XCTAssertEqual(rig.appleRecognizers, 0)
        XCTAssertEqual(rig.speechPermissionRequests, 0)
        XCTAssertEqual(rig.recorders.count, 1, "one buffer for the life of the listener")
        XCTAssertEqual(rig.microphones.count, 5)
        XCTAssertTrue(rig.microphones.allSatisfy(\.isClosed))

        let rows = try rig.perfRows()
        XCTAssertEqual(rows.count, 5)
        for row in rows {
            XCTAssertNil(row["recognizerSetupMs"])
            for field in ["engineQueueMs", "engineStartMs", "micStartMs", "micStopMs", "audioFirstBufferMs", "asrDecodeMs", "transcriptReadyMs"] {
                XCTAssertNotNil(row[field], field)
            }
            XCTAssertEqual(row["transcript"] as? String, "parakeetV3")
        }
        if let row = rows.last { print("K3 local hold:", row.filter { $0.key.hasSuffix("Ms") }) }
    }

    func testClosingTheMicrophoneDoesNotDelayDecoding() async throws {
        let gate = DispatchSemaphore(value: 0)
        rig.beforeClose = { gate.wait() } // A microphone that takes forever to stop.
        try await rig.hold(Self.speech(seconds: 0.5))
        _ = rig.release()
        await rig.waitForWords(1)
        XCTAssertEqual(rig.heard, ["gotowe"])
        XCTAssertFalse(rig.microphones[0].isClosed)
        gate.signal()
        rig.settle()
        XCTAssertTrue(rig.microphones[0].isClosed)
    }

    // MARK: Apple Speech

    func testAModelThatIsNotReadyFallsBackToAppleAsBefore() async throws {
        rig = try Rig(modelReady: false)
        XCTAssertFalse(rig.settings.localPushToTalkWasChosen)
        rig.settings.setAppleSpeechConsent(.granted) // Apple as the fallback is a recipient: the user said yes (R6).
        _ = rig.press()
        rig.settle()
        XCTAssertEqual(rig.microphones.count, 0, "as before: opened once the press is a hold")
        _ = rig.thresholdElapses(session: 1)
        await rig.startTask?.value
        XCTAssertTrue(rig.speech.isListening)
        XCTAssertEqual(rig.appleRecognizers, 1)
        XCTAssertEqual(rig.speechPermissionRequests, 1)
        rig.recognizer?.onText?("otwórz Safari")
        XCTAssertEqual(rig.release(), [.commitListening(sessionID: 1)])
        await rig.waitForWords(1)
        XCTAssertEqual(rig.heard, ["otwórz Safari"])
        rig.settle()
        XCTAssertTrue(rig.microphones.allSatisfy(\.isClosed))
        XCTAssertNotNil(try rig.perfRows().first?["recognizerSetupMs"])
    }

    func testASavedChoiceOfLiveWordsKeepsApple() async throws {
        rig.settings.localPushToTalk = false
        rig.settings.setAppleSpeechConsent(.granted)
        _ = rig.press()
        rig.settle()
        XCTAssertEqual(rig.microphones.count, 0)
        _ = rig.thresholdElapses(session: 1)
        await rig.startTask?.value
        XCTAssertEqual(rig.appleRecognizers, 1)
        _ = rig.escape()
    }

    func testAppleAsTheModelKeepsApple() async throws {
        rig.settings.voiceAccuracy = .appleOnly
        rig.settings.setAppleSpeechConsent(.granted)
        _ = rig.press()
        _ = rig.thresholdElapses(session: 1)
        await rig.startTask?.value
        XCTAssertEqual(rig.appleRecognizers, 1)
        XCTAssertEqual(rig.recorders.count, 0)
        _ = rig.escape()
    }

    func testAUserWhoChoseNoAppleIsNeverHandedToApple() async throws {
        rig = try Rig(modelReady: false)
        rig.settings.localPushToTalk = true
        _ = rig.press()
        _ = rig.thresholdElapses(session: 1)
        await rig.startTask?.value
        guard case SpeechListenerError.localModelNotReady? = rig.startError else {
            return XCTFail("expected localModelNotReady, got \(String(describing: rig.startError))")
        }
        XCTAssertEqual(rig.appleRecognizers, 0)
        XCTAssertEqual(rig.microphones.count, 0)
    }

    func testConversationStillUsesAppleAndIsLeftAloneByAPress() async throws {
        rig.settings.setAppleSpeechConsent(.granted)
        try await rig.speech.start(mode: .continuous)
        XCTAssertTrue(rig.speech.isListening)
        XCTAssertEqual(rig.appleRecognizers, 1)
        XCTAssertEqual(rig.microphones.count, 1)
        _ = rig.press()
        _ = rig.release()
        rig.settle()
        XCTAssertEqual(rig.microphones.count, 1, "a tap during a conversation opens no second microphone")
        XCTAssertTrue(rig.speech.isListening)
        rig.speech.stop()
        XCTAssertTrue(rig.microphones[0].isClosed, "closed before stop() returns, as before")
    }

    func testNoPreRollWithoutMicrophoneAccessOrWhenToldNotTo() {
        rig.microphoneAllowed = false
        _ = rig.press()
        _ = rig.release()
        rig.microphoneAllowed = true
        rig.canPreRoll = false
        _ = rig.press()
        _ = rig.release()
        rig.settle()
        XCTAssertEqual(rig.microphones.count, 0)
    }

    func testAnUnsupportedLanguageIsLookedUpOnce() async {
        let support = SpeechLocaleSupport()
        var lookups = 0
        for _ in 0..<3 {
            let found = await support.resolve(Locale(identifier: "pl-PL")) { lookups += 1; return nil }
            XCTAssertNil(found)
        }
        XCTAssertEqual(lookups, 1)
        for _ in 0..<2 {
            let found = await support.resolve(Locale(identifier: "en-US")) { lookups += 1; return Locale(identifier: "en_US") }
            XCTAssertNotNil(found)
        }
        XCTAssertEqual(lookups, 3, "a language that works is always asked about")
    }

    // MARK: Recipient of the voice (R6)

    /// The on-device model needs no answer about Apple Speech, and keeps working after a refusal.
    func testTheLocalHoldNeedsNoAnswerAndSurvivesARefusal() async throws {
        for consent in [AppleSpeechConsent.undecided, .denied] {
            rig.cleanUp()
            rig = try Rig()
            if consent == .denied { rig.settings.setAppleSpeechConsent(.denied) }
            try await rig.hold(Self.speech(seconds: 0.6))
            _ = rig.release()
            await rig.waitForWords(1)
            XCTAssertEqual(rig.heard, ["gotowe"], "\(consent)")
            XCTAssertEqual(rig.appleRecognizers, 0, "\(consent)")
            XCTAssertEqual(rig.speechPermissionRequests, 0, "\(consent)")
            XCTAssertEqual(rig.settings.appleSpeechConsent, consent, "\(consent): a local hold answers nothing")
        }
    }

    /// A new profile whose model isn't downloaded, and a profile from before 0.6.0 that chose live words with
    /// microphone access and AI on: neither has answered, so a hold that would go to Apple asks the system nothing
    /// and opens nothing. A tap still opens the bar for typing. Apple is used once the user says yes.
    func testWithoutAnAnswerAHoldThatNeedsAppleAsksNothingAndOpensNothing() async throws {
        let profiles: [(String, Bool, (UserDefaults) -> Void)] = [
            ("new profile", false, { _ in }),
            ("older profile", true, { defaults in
                defaults.set(false, forKey: "localPushToTalk")
                defaults.set(true, forKey: "hasCompletedOnboarding")
                defaults.set("activated", forKey: "aiActivationState")
            }),
        ]
        for (name, modelReady, profile) in profiles {
            rig.cleanUp()
            rig = try Rig(modelReady: modelReady, profile: profile)
            XCTAssertEqual(rig.settings.appleSpeechConsent, .undecided, name)
            XCTAssertEqual(rig.press(), [.scheduleHoldTimer(sessionID: 1)], name)
            XCTAssertEqual(rig.release(), [.cancelHoldTimer, .togglePanel], "\(name): a tap opens the bar")
            _ = rig.press()
            _ = rig.thresholdElapses(session: 2)
            await rig.startTask?.value
            guard case SpeechListenerError.appleSpeechConsentRequired? = rig.startError else {
                XCTFail("\(name): expected appleSpeechConsentRequired, got \(String(describing: rig.startError))")
                continue
            }
            rig.settle()
            XCTAssertFalse(rig.speech.isListening, name)
            XCTAssertFalse(rig.store.capturing, name)
            XCTAssertEqual(rig.speechPermissionRequests, 0, "\(name): no system prompt before the user's answer")
            XCTAssertEqual(rig.microphonePermissionRequests, 0, name)
            XCTAssertEqual(rig.appleRecognizers, 0, name)
            XCTAssertEqual(rig.microphones.count, 0, name)
            XCTAssertEqual(rig.settings.appleSpeechConsent, .undecided, "\(name): asking is not answering")
            _ = rig.release()

            rig.settings.setAppleSpeechConsent(.granted)
            _ = try await rig.appleHold()
            XCTAssertEqual(rig.speechPermissionRequests, 1, "\(name): the system prompt comes after the yes")
            XCTAssertEqual(rig.appleRecognizers, 1, name)
            _ = rig.escape()
        }
    }

    /// After a refusal, nothing that needs Apple starts and nothing falls back to Apple; a tap still opens the bar.
    func testARefusedAppleHoldAsksNothingAndATapStillOpensTheBar() async throws {
        let cases: [(String, Bool, (Rig) -> Void)] = [
            ("model not downloaded", false, { _ in }),
            ("live words chosen", true, { $0.settings.localPushToTalk = false }),
            ("Apple chosen as the engine", true, { $0.settings.voiceAccuracy = .appleOnly }),
        ]
        for (name, modelReady, choose) in cases {
            rig.cleanUp()
            rig = try Rig(modelReady: modelReady)
            choose(rig)
            rig.settings.setAppleSpeechConsent(.denied)
            XCTAssertEqual(rig.press(), [.scheduleHoldTimer(sessionID: 1)], name)
            XCTAssertEqual(rig.release(), [.cancelHoldTimer, .togglePanel], "\(name): a tap opens the bar for typing")
            _ = rig.press()
            _ = rig.thresholdElapses(session: 2)
            await rig.startTask?.value
            guard case SpeechListenerError.appleSpeechDenied? = rig.startError else {
                XCTFail("\(name): expected appleSpeechDenied, got \(String(describing: rig.startError))")
                continue
            }
            rig.settle()
            XCTAssertFalse(rig.speech.isListening, name)
            XCTAssertEqual(rig.speechPermissionRequests, 0, name)
            XCTAssertEqual(rig.microphonePermissionRequests, 0, name)
            XCTAssertEqual(rig.appleRecognizers, 0, name)
            XCTAssertEqual(rig.microphones.count, 0, name)
            _ = rig.release()
        }
    }

    /// A model that is on disk but failed to load is a local failure, unlike one never downloaded: with the
    /// default switch and even with a yes for Apple, the hold says so instead of handing the voice to Apple.
    func testAModelThatFailedToLoadIsNotReplacedByAppleEvenWithAYes() async throws {
        rig.cleanUp()
        rig = try Rig(modelFails: true)
        rig.settings.setAppleSpeechConsent(.granted)
        rig.store.prepare()
        await rig.store.waitForPreparation()
        guard case .failed = rig.store.state else { return XCTFail("expected a failed model, got \(rig.store.state)") }
        XCTAssertFalse(rig.settings.localPushToTalkWasChosen, "the default switch, as after an update")
        _ = rig.press()
        _ = rig.thresholdElapses(session: 1)
        await rig.startTask?.value
        guard case SpeechListenerError.localModelNotReady? = rig.startError else {
            return XCTFail("expected localModelNotReady, got \(String(describing: rig.startError))")
        }
        rig.settle()
        XCTAssertFalse(rig.speech.isListening)
        XCTAssertEqual(rig.appleRecognizers, 0)
        XCTAssertEqual(rig.speechPermissionRequests, 0)
        XCTAssertTrue(rig.microphones.allSatisfy(\.isClosed))
    }

    /// The way out of a failed model on the same profile, without a restart: choosing Apple in the voice settings
    /// (as `VoiceModelChoices` does) is not a yes for it, so a hold still asks nothing. After the yes, the next hold
    /// uses the chosen Apple at once; the AI model is untouched.
    func testAfterAFailedModelChoosingAppleStillNeedsAYesThenWorksAtOnce() async throws {
        rig.cleanUp()
        rig = try Rig(modelFails: true)
        rig.store.prepare()
        await rig.store.waitForPreparation()
        guard case .failed = rig.store.state else { return XCTFail("expected a failed model, got \(rig.store.state)") }
        let aiModel = rig.settings.model

        // The "Apple" row's button; its `prepare(allowDownload:)` ends at once for `.appleOnly`, so it is left out.
        rig.settings.voiceAccuracy = .appleOnly
        rig.store.select(.appleOnly)
        _ = rig.press()
        _ = rig.thresholdElapses(session: 1)
        await rig.startTask?.value
        guard case SpeechListenerError.appleSpeechConsentRequired? = rig.startError else {
            return XCTFail("expected appleSpeechConsentRequired, got \(String(describing: rig.startError))")
        }
        rig.settle()
        XCTAssertEqual(rig.speechPermissionRequests, 0, "choosing Apple is not a yes for it")
        XCTAssertEqual(rig.appleRecognizers, 0)
        XCTAssertEqual(rig.microphones.count, 0)
        _ = rig.release()

        rig.settings.setAppleSpeechConsent(.granted)
        _ = try await rig.appleHold()
        XCTAssertEqual(rig.appleRecognizers, 1, "the chosen Apple, on the next hold")
        XCTAssertEqual(rig.speechPermissionRequests, 1)
        XCTAssertEqual(rig.settings.voiceAccuracy, .appleOnly)
        XCTAssertEqual(rig.settings.model, aiModel, "the AI model is not changed")
        _ = rig.escape()
    }

    /// Revoked, and given again at once, while the system prompt is open: that start opens nothing. A new hold works.
    func testRevokingWhileTheSystemPromptIsOpenOpensNothing() async throws {
        rig.settings.localPushToTalk = false
        rig.settings.setAppleSpeechConsent(.granted)
        rig.holdsPrompt = true
        _ = rig.press()
        _ = rig.thresholdElapses(session: 1)
        try await rig.waitForPrompt()
        rig.settings.setAppleSpeechConsent(.denied)
        rig.settings.setAppleSpeechConsent(.granted)
        rig.holdsPrompt = false
        rig.answerPrompts()
        await rig.startTask?.value
        if let error = rig.startError, !Self.isRefusal(error) { XCTFail("unexpected \(error)") }
        rig.settle()
        XCTAssertFalse(rig.speech.isListening)
        XCTAssertEqual(rig.microphonePermissionRequests, 0)
        XCTAssertEqual(rig.appleRecognizers, 0)
        XCTAssertEqual(rig.microphones.count, 0)
        _ = rig.release()

        _ = try await rig.appleHold()
        XCTAssertEqual(rig.appleRecognizers, 1)
        _ = rig.escape()
    }

    /// Revoked mid-hold: the hold ends before the revocation returns, and nothing of it is sent, not even when the
    /// old engine calls its old callbacks late, before or after a quick yes and a new hold.
    func testRevokingDuringAnAppleHoldEndsItAndItsLateWordsReachNoOne() async throws {
        rig.cleanUp()
        rig = try Rig(modelReady: false) // Apple's words are the transcript.
        rig.settings.setAppleSpeechConsent(.granted)
        let first = try await rig.appleHold()
        XCTAssertEqual(rig.microphones.count, 1)
        try XCTUnwrap(rig.microphones.last).feed(Self.speech(seconds: 0.5))
        rig.recognizer?.onText?("otwórz Safari")
        // What the first engine keeps calling, whatever is connected later.
        let lateText = rig.recognizer?.onText, lateFailure = rig.recognizer?.onFailure

        rig.settings.setAppleSpeechConsent(.denied)
        XCTAssertFalse(rig.speech.isListening, "ended before the revocation returns")
        rig.settle()
        XCTAssertTrue(rig.microphones.allSatisfy(\.isClosed))
        let errors = rig.errors
        lateText?("otwórz Safari i usuń pliki")
        lateFailure?("late failure")
        XCTAssertEqual(rig.release(), [.commitListening(sessionID: first)])
        await rig.waitForDeliveries()
        XCTAssertEqual(rig.heard, [], "nothing of the revoked hold is sent")
        XCTAssertFalse(rig.partials.contains("otwórz Safari i usuń pliki"))
        XCTAssertEqual(rig.errors, errors, "a late failure of the old engine says nothing")

        rig.settings.setAppleSpeechConsent(.granted)
        _ = try await rig.appleHold()
        XCTAssertEqual(rig.appleRecognizers, 2)
        lateText?("usuń pliki")
        lateFailure?("late failure")
        XCTAssertTrue(rig.speech.isListening, "the new hold is not ended by the old engine")
        XCTAssertEqual(rig.recognizer?.ends, 0, "nor is its engine replaced")
        XCTAssertFalse(rig.partials.contains("usuń pliki"))
        XCTAssertEqual(rig.errors, errors)
        rig.recognizer?.onText?("pokaż notatki")
        _ = rig.release()
        await rig.waitForWords(1)
        XCTAssertEqual(rig.heard, ["pokaż notatki"])
    }

    /// Revoked right after the release, before the queued utterance had its turn: its audio never reaches the
    /// model and nothing is sent. The same hold after a yes is decoded and sent.
    func testRevokingRightAfterAReleaseDecodesAndSendsNothing() async throws {
        rig.settings.localPushToTalk = false // Apple's live words, the local model for the final text.
        rig.settings.setAppleSpeechConsent(.granted)
        let first = try await rig.appleHold()
        XCTAssertEqual(rig.microphones.count, 1)
        try XCTUnwrap(rig.microphones.last).feed(Self.speech(seconds: 0.6))
        rig.recognizer?.onText?("otwórz Safari")
        XCTAssertEqual(rig.release(), [.commitListening(sessionID: first)])
        rig.settings.setAppleSpeechConsent(.denied)
        await rig.waitForDeliveries()
        XCTAssertEqual(rig.decoded.count, 0, "no decoder starts for the queued audio")
        XCTAssertEqual(rig.heard, [])

        // The same hold after a yes. Its delivery runs after the revoked one's turn, so a decoder started for the
        // revoked audio would show up in the counts below.
        rig.settings.setAppleSpeechConsent(.granted)
        _ = try await rig.appleHold()
        XCTAssertEqual(rig.microphones.count, 2)
        try XCTUnwrap(rig.microphones.last).feed(Self.speech(seconds: 0.6))
        rig.recognizer?.onText?("otwórz Safari")
        _ = rig.release()
        await rig.waitForWords(1)
        XCTAssertEqual(rig.decoded.count, 1)
        XCTAssertEqual(rig.heard, ["gotowe"])
    }

    /// The current Apple engine fails mid-hold: one error, listening and the microphone end, no other engine is
    /// made, and nothing is sent on release.
    func testAFailingAppleRecognizerEndsTheHoldWithOneErrorAndNoOtherEngine() async throws {
        rig.settings.localPushToTalk = false
        rig.settings.setAppleSpeechConsent(.granted)
        let session = try await rig.appleHold()
        let engine = try XCTUnwrap(rig.recognizer)
        engine.onText?("otwórz Safari")
        let failure = try XCTUnwrap(engine.onFailure)
        failure("recognizer stopped")
        XCTAssertFalse(rig.speech.isListening, "ended before the failure returns")
        XCTAssertEqual(rig.errors, ["recognizer stopped"])
        XCTAssertEqual(rig.appleRecognizers, 1, "no other engine takes over")
        XCTAssertEqual(rig.speechPermissionRequests, 1)
        failure("recognizer stopped")
        XCTAssertEqual(rig.errors, ["recognizer stopped"], "reported once")
        rig.settle()
        XCTAssertTrue(rig.microphones.allSatisfy(\.isClosed))
        XCTAssertEqual(rig.release(), [.commitListening(sessionID: session)])
        await rig.waitForDeliveries()
        XCTAssertEqual(rig.heard, [])
        XCTAssertEqual(rig.decoded.count, 0)
    }

    private static func isRefusal(_ error: Error) -> Bool {
        switch error as? SpeechListenerError {
        case .appleSpeechDenied?, .appleSpeechConsentRequired?: return true
        default: return false
        }
    }

    // MARK: Audio

    /// 16 kHz mono "speech" that starts at full level on its first sample; syllables unless `steady`.
    private static func speech(seconds: Double, rate: Double = 16_000, frequency: Double = 310, steady: Bool = false) -> [Float] {
        (0..<Int(seconds * rate)).map { i in
            let time = Double(i) / rate
            let level = steady || time.truncatingRemainder(dividingBy: 0.3) < 0.2 ? 0.4 : 0.01
            return Float(level * cos(2 * .pi * frequency * time))
        }
    }

    /// How many samples of `reference`'s beginning `audio` lacks: where the two match best.
    private static func shift(of audio: [Float], against reference: [Float]) -> Int {
        let length = min(audio.count, reference.count, 8_000) - 400
        func match(_ lag: Int) -> Float {
            (200..<200 + length).reduce(0) { $0 + audio[$1 - max(0, lag)] * reference[$1 + min(0, lag)] }
        }
        // `lag` samples missing: audio[i - lag] is reference[i].
        return (-200...200).max { match($0) < match($1) } ?? 0
    }

    private static func write(_ samples: [Float], rate: Double, to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
        try file.write(from: FakeMicrophone.buffer(samples[...], rate: rate))
    }

    private static func read(_ url: URL, seconds: Double) throws -> ([Float], Double) {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let frames = AVAudioFrameCount(min(Double(file.length), seconds * rate))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        try file.read(into: buffer, frameCount: frames)
        return (Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))), rate)
    }
}

// MARK: - The rig

private final class FakeMicrophone: OpenMicrophone, @unchecked Sendable {
    private let lock = NSLock()
    private let sink: SpeechAudioSink
    private let onClose: @Sendable () -> Void
    private var closed = false

    init(sink: SpeechAudioSink, onClose: @escaping @Sendable () -> Void) {
        self.sink = sink
        self.onClose = onClose
    }

    var isClosed: Bool { lock.withLock { closed } }
    var isRunning: Bool { !isClosed }
    var notificationSource: AnyObject { self }

    func close() {
        onClose()
        lock.withLock { closed = true }
    }

    /// 100 ms buffers, as the tap delivers them.
    func feed(_ samples: [Float], rate: Double = 16_000) {
        let size = Int(rate / 10)
        for start in stride(from: 0, to: samples.count, by: size) {
            sink.consume(Self.buffer(samples[start..<min(start + size, samples.count)], rate: rate))
        }
    }

    static func buffer(_ samples: ArraySlice<Float>, rate: Double) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count)))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, sample) in samples.enumerated() { buffer.floatChannelData![0][i] = sample }
        return buffer
    }
}

@MainActor
private final class FakeRecognizer: LiveSpeechEngine {
    var onText: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var ends = 0
    func attach(_ sink: SpeechAudioSink) {}
    func startNextUtterance() {}
    func end() { ends += 1 }
}

/// What happens off the main thread.
private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _microphones: [FakeMicrophone] = []
    private var _decoded: [[Float]] = []
    private var _beforeOpen: @Sendable () -> Void = {}
    private var _beforeClose: @Sendable () -> Void = {}
    private var _reply: @Sendable ([Float]) -> String = { _ in "gotowe" }
    private var _failure: ModelTranscriptOutcome?

    var events: [String] { get { lock.withLock { _events } } set { lock.withLock { _events = newValue } } }
    var microphones: [FakeMicrophone] { get { lock.withLock { _microphones } } set { lock.withLock { _microphones = newValue } } }
    var decoded: [[Float]] { get { lock.withLock { _decoded } } set { lock.withLock { _decoded = newValue } } }
    var beforeOpen: @Sendable () -> Void { get { lock.withLock { _beforeOpen } } set { lock.withLock { _beforeOpen = newValue } } }
    var beforeClose: @Sendable () -> Void { get { lock.withLock { _beforeClose } } set { lock.withLock { _beforeClose = newValue } } }
    var reply: @Sendable ([Float]) -> String { get { lock.withLock { _reply } } set { lock.withLock { _reply = newValue } } }
    var failure: ModelTranscriptOutcome? { get { lock.withLock { _failure } } set { lock.withLock { _failure = newValue } } }
}

private enum RigError: Error {
    case noPrompt
}

/// `AppDelegate`'s part: the state machine's effects, applied to a real `SpeechListener`. The test plays the hold timer.
@MainActor
private final class Rig {
    let folder: URL
    let settings: AppSettings
    let store: VoiceModelStore
    private(set) var speech: SpeechListener!
    private(set) var heard: [String] = []
    private(set) var recorders: [UtteranceRecorder] = []
    private(set) var appleRecognizers = 0
    private(set) var speechPermissionRequests = 0
    private(set) var microphonePermissionRequests = 0
    /// Every live text the listener showed, in order.
    private(set) var partials: [String] = []
    /// While true, the Speech Recognition prompt stays open until `answerPrompts()`.
    var holdsPrompt = false
    private var prompts: [CheckedContinuation<Void, Never>] = []
    private(set) var recognizer: FakeRecognizer?
    private(set) var startTask: Task<Void, Never>?
    private(set) var startError: Error?
    var microphoneAllowed = true
    var microphoneStatus = AVAuthorizationStatus.authorized
    var canPreRoll = true

    private let suite: String
    private let perf: PerfTrace
    private let box = Box()
    private var ptt = PushToTalkStateMachine()

    var microphones: [FakeMicrophone] { box.microphones }
    var events: [String] { box.events }
    var openInputs: Int { microphones.filter { !$0.isClosed }.count }
    var decoded: [[Float]] { box.decoded }
    var recorder: UtteranceRecorder { recorders[0] }
    var beforeOpen: @Sendable () -> Void { get { box.beforeOpen } set { box.beforeOpen = newValue } }
    var beforeClose: @Sendable () -> Void { get { box.beforeClose } set { box.beforeClose = newValue } }
    var reply: @Sendable ([Float]) -> String { get { box.reply } set { box.reply = newValue } }
    /// When set, the model gives this instead of a transcript.
    var failure: ModelTranscriptOutcome? { get { box.failure } set { box.failure = newValue } }
    private(set) var errors: [String] = []

    /// - Parameters:
    ///   - modelFails: The model is on disk but can't be loaded (`VoiceModelState.failed` once prepared).
    ///   - profile: Preferences saved before the app starts, e.g. by an older version.
    init(modelReady: Bool = true, modelFails: Bool = false, profile: (UserDefaults) -> Void = { _ in }) throws {
        suite = "app.glide.tests.preroll-\(UUID())"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = InMemoryDefaults(suiteName: suite)!
        profile(defaults)
        settings = AppSettings(defaults: defaults)
        settings.voiceLocale = "pl-PL"
        settings.voiceAccuracy = .parakeetV3
        perf = PerfTrace(file: folder.appendingPathComponent("perf.jsonl"), isEnabled: { true })
        let box = self.box
        let decoder: VoiceModelStore.Decoder = { samples, _ in
            box.decoded.append(samples)
            if let failure = box.failure { return failure }
            return .text(box.reply(samples))
        }
        if modelFails {
            store = VoiceModelStore(selection: .parakeetV3, root: folder,
                                    loader: { _, _ in throw CocoaError(.fileReadCorruptFile) },
                                    isDownloaded: { _, _ in true }, perf: perf)
        } else {
            store = VoiceModelStore(selection: .parakeetV3, root: folder, decoder: modelReady ? decoder : nil, perf: perf)
        }
        speech = SpeechListener(settings: settings, voiceModel: store, environment: SpeechEnvironment(
            requestSpeechRecognition: { [weak self] in
                self?.speechPermissionRequests += 1
                await self?.promptIsAnswered()
                return .authorized
            },
            requestMicrophone: { [weak self] in
                self?.microphonePermissionRequests += 1
                return self?.microphoneStatus ?? .denied
            },
            microphoneAllowed: { [weak self] in self?.microphoneAllowed ?? false },
            openMicrophone: { _, sink, stillWanted in
                box.beforeOpen()
                guard stillWanted() else { throw CancellationError() }
                let microphone = FakeMicrophone(sink: sink) { box.beforeClose(); box.events.append("close") }
                box.events.append("open")
                box.microphones.append(microphone)
                return microphone
            },
            makeRecognizer: { [weak self] _ in
                let recognizer = FakeRecognizer()
                self?.appleRecognizers += 1
                self?.recognizer = recognizer
                return recognizer
            },
            makeRecorder: { [weak self] in
                let recorder = UtteranceRecorder()
                self?.recorders.append(recorder)
                return recorder
            },
            perf: perf))
        speech.onError = { [weak self] message in self?.errors.append(message) }
        speech.onPartial = { [weak self] text in self?.partials.append(text) }
        speech.onUtterance = { [weak self] text in
            self?.heard.append(text)
            self?.perf.submitted(voice: true, characters: text.count)
            self?.perf.finish(self?.perf.takeSubmitted(.local), .done)
        }
    }

    func cleanUp() {
        holdsPrompt = false
        answerPrompts()
        speech.stop()
        settle()
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Keys

    func press() -> [PushToTalkEffect] { apply(ptt.hotkeyPressed(pttEnabled: true)) }
    func release() -> [PushToTalkEffect] { apply(ptt.hotkeyReleased()) }
    func escape() -> [PushToTalkEffect] { apply(ptt.cancel()) }
    func thresholdElapses(session: UInt64) -> [PushToTalkEffect] { apply(ptt.holdThresholdElapsed(sessionID: session)) }

    /// Presses, speaks from the first moment, and keeps holding: 200 ms of it come before the threshold.
    func hold(_ samples: [Float], rate: Double = 16_000) async throws {
        guard case .scheduleHoldTimer(let session)? = press().last else { return XCTFail("not a press") }
        settle()
        let microphone = try XCTUnwrap(microphones.last)
        let before = min(samples.count, Int(0.2 * rate))
        microphone.feed(Array(samples[..<before]), rate: rate)
        XCTAssertEqual(thresholdElapses(session: session), [.beginListening(sessionID: session)])
        await startTask?.value
        if let startError { throw startError }
        XCTAssertEqual(ptt.state, .recording(sessionID: session))
        microphone.feed(Array(samples[before...]), rate: rate)
    }

    /// Presses and keeps holding a hold that goes to Apple Speech: no microphone before the threshold.
    @discardableResult
    func appleHold() async throws -> UInt64 {
        guard case .scheduleHoldTimer(let session)? = press().last else {
            XCTFail("not a press")
            return 0
        }
        XCTAssertEqual(thresholdElapses(session: session), [.beginListening(sessionID: session)])
        await startTask?.value
        if let startError { throw startError }
        XCTAssertTrue(speech.isListening)
        XCTAssertEqual(ptt.state, .recording(sessionID: session))
        return session
    }

    // MARK: System prompt

    var openPrompts: Int { prompts.count }

    func answerPrompts() {
        let open = prompts
        prompts = []
        for prompt in open { prompt.resume() }
    }

    private func promptIsAnswered() async {
        guard holdsPrompt else { return }
        await withCheckedContinuation { prompts.append($0) }
    }

    private func apply(_ effects: [PushToTalkEffect]) -> [PushToTalkEffect] {
        for effect in effects {
            switch effect {
            case .scheduleHoldTimer:
                perf.beginCapture(.ptt)
                perf.mark(.hotkeyDown)
            case .cancelHoldTimer, .cancelListening: perf.discardCapture()
            case .beginListening: perf.mark(.holdElapsed)
            case .commitListening: perf.mark(.hotkeyUp)
            case .togglePanel: break
            }
            speech.preRoll(for: effect, allowed: canPreRoll)
            switch effect {
            case .beginListening(let session):
                startError = nil
                startTask = Task {
                    do {
                        try await speech.start(mode: .pushToTalk)
                        guard !Task.isCancelled, speech.isListening else { return }
                        _ = apply(ptt.listeningStarted(sessionID: session))
                    } catch { startError = error }
                }
            case .cancelListening:
                startTask?.cancel()
                speech.cancelPendingDeliveries()
                speech.stop()
            case .commitListening: speech.stopAndCommit()
            default: break
            }
        }
        return effects
    }

    // MARK: Waiting

    /// The microphone queue has nothing left to do.
    func settle() { HeldMicrophone.queue.sync {} }

    func waitForDecodes(_ count: Int) async { await wait("decodes") { self.decoded.count >= count } }
    func waitForWords(_ count: Int) async { await wait("utterances") { self.heard.count >= count } }
    func waitForErrors(_ count: Int) async { await wait("errors") { self.errors.count >= count } }
    /// Waits for the open prompt. Without one, answers any, stops holding them and throws: nothing is left hanging.
    func waitForPrompt() async throws {
        await wait("prompt") { self.openPrompts > 0 }
        guard openPrompts > 0 else {
            holdsPrompt = false
            answerPrompts()
            throw RigError.noPrompt
        }
    }
    func waitForDeliveries() async { await wait("deliveries") { !self.speech.isWaitingForModel } }

    private func wait(_ what: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("no \(what)") }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func perfRows() throws -> [[String: Any]] {
        perf.flush()
        let text = try String(contentsOf: folder.appendingPathComponent("perf.jsonl"), encoding: .utf8)
        return try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }
}
