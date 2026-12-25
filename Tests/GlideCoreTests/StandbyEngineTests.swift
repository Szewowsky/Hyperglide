import XCTest
@testable import GlideCore

@MainActor
final class StandbyEngineTests: XCTestCase {
    private final class FakeAudio: StandbyAudioControlling {
        var audioSnapshot = StandbyAudioSnapshot()
        var captureModes: [StandbyCaptureMode] = []
        var clearCount = 0
        var prefixSamplesValue: [Float]? = [Float](repeating: 0.1, count: 28_000)
        var utteranceSamplesValue: [Float]? = [Float](repeating: 0.1, count: 40_000)

        var lastMode: StandbyCaptureMode? { captureModes.last }

        func setCaptureMode(_ mode: StandbyCaptureMode) {
            captureModes.append(mode)
        }

        func clearSamples() {
            clearCount += 1
            audioSnapshot.secondsSinceFirstVoice = nil
            audioSnapshot.utteranceSeconds = 0
        }

        func prefixSamples(preRollSeconds: TimeInterval, maxSeconds: TimeInterval) -> [Float]? {
            prefixSamplesValue
        }

        func peekUtteranceSamples(preRollSeconds: TimeInterval) -> [Float]? {
            utteranceSamplesValue
        }

        func advance(seconds: TimeInterval, voiced: Bool) {
            audioSnapshot.streamSeconds += seconds
            if voiced {
                audioSnapshot.voicedWindows += max(1, Int((seconds / 0.05).rounded()))
                audioSnapshot.voicedSeconds += seconds
                audioSnapshot.silenceSeconds = 0
                audioSnapshot.secondsSinceFirstVoice = (audioSnapshot.secondsSinceFirstVoice ?? 0) + seconds
                audioSnapshot.utteranceSeconds += seconds
            } else {
                audioSnapshot.silenceSeconds = audioSnapshot.silenceSeconds.isFinite
                    ? audioSnapshot.silenceSeconds + seconds : .infinity
                if let since = audioSnapshot.secondsSinceFirstVoice {
                    audioSnapshot.secondsSinceFirstVoice = since + seconds
                    audioSnapshot.utteranceSeconds += seconds
                }
            }
        }
    }

    private final class FakeTranscriber: StandbyTranscribing {
        var scripted: [StandbyTranscriptOutcome] = []
        var receivedSampleCounts: [Int] = []
        var receivedLocales: [String] = []
        var concurrentCalls = 0
        var maxConcurrentCalls = 0
        var gate: CheckedContinuation<StandbyTranscriptOutcome, Never>?
        var suspendNextCall = false

        func transcribeForStandby(_ samples: [Float], localeIdentifier: String,
                                  timeout: Duration) async -> StandbyTranscriptOutcome {
            concurrentCalls += 1
            maxConcurrentCalls = max(maxConcurrentCalls, concurrentCalls)
            defer { concurrentCalls -= 1 }
            receivedSampleCounts.append(samples.count)
            receivedLocales.append(localeIdentifier)
            if suspendNextCall {
                suspendNextCall = false
                return await withCheckedContinuation { continuation in
                    gate = continuation
                }
            }
            return scripted.isEmpty ? .text("") : scripted.removeFirst()
        }
    }

    private final class FakeClock: @unchecked Sendable {
        var current: TimeInterval = 100
        var pendingSleeps: [CheckedContinuation<Void, Never>] = []
        func now() -> TimeInterval { current }
        func advance(_ seconds: TimeInterval) { current += seconds }
    }

    private func makeRig() -> (StandbyEngine, FakeAudio, FakeTranscriber, FakeClock, EventBox) {
        let audio = FakeAudio()
        let transcriber = FakeTranscriber()
        let clock = FakeClock()
        let events = EventBox()
        let engine = StandbyEngine(
            audio: audio,
            transcriber: transcriber,
            now: { clock.now() },
            sleep: { _ in
                await withCheckedContinuation { cont in
                    clock.pendingSleeps.append(cont)
                }
            }
        )
        engine.onEvent = { events.items.append($0) }
        return (engine, audio, transcriber, clock, events)
    }

    private final class EventBox {
        var items: [StandbyEvent] = []
        var commands: [String] {
            items.compactMap { if case .command(let cmd) = $0 { return cmd } else { return nil } }
        }
    }

    func testSilenceTriggersNoDecodingAndStaysSilent() {
        let (engine, audio, transcriber, clock, events) = makeRig()
        engine.start(localeIdentifier: "pl-PL")
        XCTAssertEqual(engine.phase, .watching)
        XCTAssertEqual(audio.lastMode, .silent(notifyActivity: false))

        for _ in 0..<100 {
            clock.advance(0.1)
            audio.advance(seconds: 0.1, voiced: false)
            engine.handleAudioActivity()
        }

        XCTAssertEqual(transcriber.receivedSampleCounts.count, 0)
        XCTAssertEqual(engine.decodeCount, 0)
        XCTAssertEqual(events.commands, [])
    }

    func testBriefClickBelowMinimumSpeechIsIgnoredWithoutDecoding() {
        let (engine, audio, transcriber, clock, _) = makeRig()
        engine.start(localeIdentifier: "pl-PL")
        let clearsBefore = audio.clearCount

        audio.advance(seconds: 0.1, voiced: true)
        engine.handleAudioActivity()
        clock.advance(0.6)
        audio.advance(seconds: 0.6, voiced: false)
        engine.handleAudioActivity()

        XCTAssertEqual(transcriber.receivedSampleCounts.count, 0)
        XCTAssertGreaterThan(audio.clearCount, clearsBefore)
        XCTAssertEqual(audio.lastMode, .silent(notifyActivity: false))
    }

    func testContinuous60SecondNonWakeSpeechRunsAtMostOneDecode() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [.text("Dzisiaj porozmawiamy o architekturze")]
        engine.start(localeIdentifier: "pl-PL")

        for _ in 0..<600 {
            clock.advance(0.1)
            audio.advance(seconds: 0.1, voiced: true)
            engine.handleAudioActivity()
            await engine.waitForActiveDecode()
        }

        XCTAssertEqual(engine.decodeCount, 1, "60 s of continuous speech without wake phrase gets at most 1 decode")
        XCTAssertEqual(audio.lastMode, .draining)
        XCTAssertEqual(events.commands, [])

        // After >= 0.5 s silence, it returns to silent watching ready for the next utterance.
        clock.advance(0.6)
        audio.advance(seconds: 0.6, voiced: false)
        engine.handleAudioActivity()
        XCTAssertEqual(audio.lastMode, .silent(notifyActivity: false))
    }

    func testOneBreathCommandDecodesFullUtteranceAndReverifiesWakePhrase() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [
            .text("Hej Hyperglide, otwó"),
            .text("Hej Hyperglide, otwórz Notatki."),
        ]
        engine.start(localeIdentifier: "pl-PL")

        for _ in 0..<15 {
            clock.advance(0.1)
            audio.advance(seconds: 0.1, voiced: true)
            engine.handleAudioActivity()
        }
        await engine.waitForActiveDecode()
        XCTAssertEqual(engine.phase, .listeningCommand)
        XCTAssertEqual(audio.lastMode, .capturing(emitLevels: true))

        // Finish speaking and pause 0.6 s (`UtteranceEnd.silence`).
        audio.advance(seconds: 0.5, voiced: true)
        engine.handleAudioActivity()
        for _ in 0..<6 {
            clock.advance(0.1)
            audio.advance(seconds: 0.1, voiced: false)
            engine.handleAudioActivity()
        }
        await engine.waitForActiveDecode()

        XCTAssertEqual(events.commands, ["otwórz Notatki."])
        XCTAssertEqual(engine.phase, .watching)
        XCTAssertEqual(audio.lastMode, .silent(notifyActivity: false))
        XCTAssertEqual(transcriber.receivedSampleCounts.count, 2)
        XCTAssertLessThan(transcriber.receivedSampleCounts[0], 32_000, "prefix stays strictly below 2.0 s")
    }

    func testOneBreathReverificationRejectsNarrativeOrMismatch() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [
            .text("Hej Hyperglide"),
            .text("Hej, Hyperglide ma nową wersję"),
        ]
        engine.start(localeIdentifier: "pl-PL")

        audio.advance(seconds: 1.5, voiced: true)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()
        XCTAssertEqual(engine.phase, .listeningCommand)

        audio.advance(seconds: 0.7, voiced: false)
        clock.advance(0.7)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        XCTAssertEqual(events.commands, [])
        XCTAssertEqual(engine.phase, .watching)
    }

    func testOpenEndingWaitsForUnfinishedSilenceBeforeCommitting() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [
            .text("Hej Hyperglide, zapisz"),
            .text("Hej Hyperglide, zapisz to i"),
            .text("Hej Hyperglide, zapisz to i pokaż półkę"),
        ]
        engine.start(localeIdentifier: "pl-PL")

        audio.advance(seconds: 1.5, voiced: true)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        // Pause 0.6 s after dangling "i": must NOT commit yet (needs 1.2 s).
        audio.advance(seconds: 0.6, voiced: false)
        clock.advance(0.6)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()
        XCTAssertEqual(events.commands, [])
        XCTAssertEqual(engine.phase, .listeningCommand)

        // User resumes before 1.2 s and finishes the sentence.
        audio.advance(seconds: 0.5, voiced: true)
        engine.handleAudioActivity()
        audio.advance(seconds: 0.6, voiced: false)
        clock.advance(0.6)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        XCTAssertEqual(events.commands, ["zapisz to i pokaż półkę"])
        XCTAssertEqual(engine.phase, .watching)
    }

    func testWakeOnlyOpensEightSecondWindowAndAcceptsShortFollowUp() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [
            .text("Hej Hyperglide"),
            .text("Hej Hyperglide"),
            .text("nie"),
        ]
        engine.start(localeIdentifier: "pl-PL")

        audio.advance(seconds: 1.5, voiced: true)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        audio.advance(seconds: 0.6, voiced: false)
        clock.advance(0.6)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        XCTAssertTrue(events.items.contains(.wakeOnlyDetected))
        XCTAssertEqual(engine.phase, .listeningCommand)

        // Wait 3 s (within 8 s), then say a short "nie" (< 0.3 s raw -> padded to 0.5 s).
        clock.advance(3.0)
        audio.advance(seconds: 3.0, voiced: false)
        engine.handleAudioActivity()
        audio.utteranceSamplesValue = [Float](repeating: 0.2, count: 3_200) // 0.2 s
        audio.advance(seconds: 0.2, voiced: true)
        engine.handleAudioActivity()
        audio.advance(seconds: 0.6, voiced: false)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        XCTAssertEqual(events.commands, ["nie"])
        XCTAssertEqual(transcriber.receivedSampleCounts.last, 8_000, "short 'nie' is padded to 0.5 s")
        XCTAssertEqual(engine.phase, .watching)
    }

    func testWakeOnlyTimesOutAfterEightSecondsOfSilence() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [.text("Hey Hyperglide"), .text("Hey Hyperglide")]
        engine.start(localeIdentifier: "en-US")

        audio.advance(seconds: 1.5, voiced: true)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()
        audio.advance(seconds: 0.6, voiced: false)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        XCTAssertEqual(engine.phase, .listeningCommand)
        clock.advance(7.5)
        engine.tick()
        XCTAssertEqual(engine.phase, .listeningCommand)

        clock.advance(0.6)
        engine.tick()
        XCTAssertTrue(events.items.contains(.followUpTimedOut))
        XCTAssertEqual(engine.phase, .watching)
    }

    func testCommandLongerThan30SecondsAbortsWithTooLong() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [.text("Hej Hyperglide, napisz")]
        engine.start(localeIdentifier: "pl-PL")

        audio.advance(seconds: 1.5, voiced: true)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()
        XCTAssertEqual(engine.phase, .listeningCommand)

        clock.advance(29.0)
        audio.advance(seconds: 29.0, voiced: true) // total 30.5 s > 30 s
        engine.handleAudioActivity()

        XCTAssertTrue(events.items.contains(.tooLong))
        XCTAssertEqual(events.commands, [])
        XCTAssertEqual(engine.phase, .watching)
    }

    func testSingleDecodeInFlightWithNoQueueAndInterruptDiscardsLateResult() async {
        let (engine, audio, transcriber, _, events) = makeRig()
        transcriber.suspendNextCall = true
        engine.start(localeIdentifier: "pl-PL")

        audio.advance(seconds: 1.5, voiced: true)
        engine.handleAudioActivity()
        XCTAssertTrue(engine.isDecoding)
        await Task.yield()

        // More audio while decode is running must NOT start a second decode.
        audio.advance(seconds: 1.0, voiced: true)
        engine.handleAudioActivity()
        XCTAssertEqual(engine.decodeCount, 1)
        XCTAssertEqual(transcriber.maxConcurrentCalls, 1)

        // Interrupt while in flight: late decode result must be discarded.
        engine.interrupt()
        XCTAssertFalse(engine.isDecoding)
        transcriber.gate?.resume(returning: .text("Hej Hyperglide, otwórz Notatki"))
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(engine.phase, .watching)
        XCTAssertEqual(events.commands, [])
    }

    // MARK: Second readings

    /// Says something for 1.5 s, lets the prefix be read, and optionally goes on talking before falling silent.
    private func speak(_ engine: StandbyEngine, _ audio: FakeAudio, more: TimeInterval) async {
        audio.advance(seconds: 1.5, voiced: true)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()
        if more > 0 { audio.advance(seconds: more, voiced: true) }
        audio.advance(seconds: 0.7, voiced: false)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()
    }

    func testAlmostHeardPrefixIsReadOnceMoreOnShorterAudio() async {
        let (engine, audio, transcriber, _, events) = makeRig()
        transcriber.scripted = [.text("Hey hypogly."), .text("Hey hyperglide."), .text("Hey hyperglide, go back.")]
        engine.start(localeIdentifier: "en-US")
        await speak(engine, audio, more: 0.5)

        XCTAssertEqual(events.commands, ["go back."])
        XCTAssertEqual(transcriber.receivedSampleCounts, [28_000, 25_600, 40_000])
        XCTAssertEqual(transcriber.maxConcurrentCalls, 1)
    }

    func testPrefixIsNeverReadAThirdTime() async {
        let (engine, audio, transcriber, _, events) = makeRig()
        transcriber.scripted = [.text("Hey hypogly."), .text("Hey hypogly."), .text("Hey hyperglide, stop")]
        engine.start(localeIdentifier: "en-US")
        await speak(engine, audio, more: 0.5)

        XCTAssertEqual(engine.decodeCount, 2)
        XCTAssertEqual(events.commands, [])
        XCTAssertEqual(engine.phase, .watching)
    }

    func testOrdinaryNarrationAndSoundAlikesGetNoSecondReading() async {
        for text in ["Dzisiaj porozmawiamy", "Hej, hyperlink nie działa", "Hej, Hyperglide ma nową", "Hey guys, open Notes"] {
            let (engine, audio, transcriber, _, events) = makeRig()
            transcriber.scripted = [.text(text), .text("Hej Hyperglide, stop"), .text("Hej Hyperglide, stop")]
            engine.start(localeIdentifier: "pl-PL")
            await speak(engine, audio, more: 0.5)
            XCTAssertEqual(engine.decodeCount, 1, text)
            XCTAssertEqual(events.commands, [], text)
        }
    }

    func testSecondReadingOfTheSameWordsCannotLoseThePhrase() async {
        let (engine, audio, transcriber, _, events) = makeRig()
        transcriber.scripted = [.text("Hej hyperglide."), .text("Hej hipergo.")]
        engine.start(localeIdentifier: "pl-PL")
        await speak(engine, audio, more: 0)

        XCTAssertTrue(events.items.contains(.wakeOnlyDetected))
        XCTAssertEqual(engine.decodeCount, 2)
    }

    func testWholeUtteranceWithoutThePhraseIsReadOnceMoreThenRejected() async {
        for (last, expected) in [("Hey hype glide, louder.", ["louder."]), ("Hey high could blow, louder.", [])] {
            let (engine, audio, transcriber, _, events) = makeRig()
            transcriber.scripted = [.text("Hey hyperglide, loud."), .text("Hey high could blow, louder."), .text(last),
                                    .text("Hey hyperglide, louder.")]
            engine.start(localeIdentifier: "en-US")
            await speak(engine, audio, more: 0.5)
            XCTAssertEqual(events.commands, expected)
            XCTAssertEqual(engine.decodeCount, 3)
            XCTAssertEqual(engine.phase, .watching)
        }
    }

    func testDifferentWordsInTheWholeUtteranceRejectAtOnce() async {
        let (engine, audio, transcriber, _, events) = makeRig()
        transcriber.scripted = [.text("Hej hyperglide."), .text("Hej, hyperlink nie działa."), .text("Hej Hyperglide, stop")]
        engine.start(localeIdentifier: "pl-PL")
        await speak(engine, audio, more: 0)

        XCTAssertEqual(engine.decodeCount, 2)
        XCTAssertFalse(events.items.contains(.wakeOnlyDetected))
        XCTAssertEqual(events.commands, [])
    }

    func testBriefClickDuringFollowUpWindowReturnsToCountdownInsteadOfEnding() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        transcriber.scripted = [
            .text("Hej Hyperglide"),
            .text("Hej Hyperglide"),
            .text("otwórz Notatki"),
        ]
        engine.start(localeIdentifier: "pl-PL")

        // Say wake-only -> enters 8 s follow-up window (.listeningCommand).
        await speak(engine, audio, more: 0)
        XCTAssertEqual(events.items.last, .wakeOnlyDetected)
        XCTAssertEqual(engine.phase, .listeningCommand)

        // Advance 1 s, then feed a brief 0.1 s click (< minimumSpeechSeconds) followed by 1.0 s silence.
        clock.advance(1.0)
        audio.advance(seconds: 0.1, voiced: true)
        engine.handleAudioActivity()
        clock.advance(1.0)
        audio.advance(seconds: 1.0, voiced: false)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        // Engine MUST remain in .listeningCommand (back in 8 s countdown), with zero timeout!
        XCTAssertEqual(engine.phase, .listeningCommand, "brief click must not abort the 8 s follow-up window")
        XCTAssertFalse(events.items.contains(.followUpTimedOut))

        // Now speak the real command within the remaining window -> command is delivered!
        clock.advance(0.5)
        audio.advance(seconds: 0.9, voiced: true)
        engine.handleAudioActivity()
        audio.advance(seconds: 0.9, voiced: false)
        engine.handleAudioActivity()
        await engine.waitForActiveDecode()

        XCTAssertEqual(events.commands, ["otwórz Notatki"])
        XCTAssertEqual(engine.phase, .watching)
    }

    func testLatePrefixDecodeFromInterruptedUtteranceIsIgnoredEvenWhenNewUtteranceIsActive() async {
        let (engine, audio, transcriber, clock, events) = makeRig()
        engine.start(localeIdentifier: "pl-PL")

        // Utterance 1 starts and suspends inside prefix decode.
        transcriber.suspendNextCall = true
        audio.advance(seconds: 1.6, voiced: true)
        engine.handleAudioActivity()
        for _ in 0..<20 where transcriber.gate == nil { await Task.yield() }
        let staleGate = transcriber.gate
        transcriber.gate = nil
        XCTAssertNotNil(staleGate)
        XCTAssertTrue(engine.isDecoding)

        // Interrupt cancels utterance 1 and bumps generation; utterance 2 begins collecting prefix.
        engine.interrupt()
        XCTAssertFalse(engine.isDecoding)
        clock.advance(0.2)
        audio.advance(seconds: 0.2, voiced: true)
        engine.handleAudioActivity()

        // Now the stale prefix decode from utterance 1 finally returns "Hej Hyperglide, stop"!
        staleGate?.resume(returning: .text("Hej Hyperglide, stop"))
        await Task.yield()
        await Task.yield()

        // Must be completely ignored: phase remains .watching (never promoted to .listeningCommand), zero commands!
        XCTAssertEqual(engine.phase, .watching, "late prefix decode from pre-interrupt generation must be discarded")
        XCTAssertEqual(events.commands, [])
    }
}
