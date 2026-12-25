import AVFoundation
import FluidAudio
import GlideCore
import XCTest
@testable import Glide

/// Unit tests for ticket 09 app-side pieces: dedicated Parakeet lane & reservation in `VoiceModelStore` (K1),
/// zero-conversion silence & sample zeroing on one open `SpeechAudioSink` (K3), and FluidAudio log silencing (K4).
@MainActor
final class StandbySessionTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("app.glide.tests.standby-\(UUID())")
    }

    override func tearDown() async throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func pcmBuffer(amplitude: Float, frames: Int = 4_800, rate: Double = 48_000,
                           noise: Bool = false, seed: inout UInt64) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                                 channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = try XCTUnwrap(buffer.floatChannelData)[0]
        if noise {
            // Deterministic LCG uniform noise scaled to match target RMS (`amplitude`).
            for i in 0..<frames {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let unit = Float(Double(seed >> 33) / Double(1 << 31)) * 2 - 1 // [-1, 1]
                data[i] = unit * amplitude * 1.7320508
            }
        } else {
            for i in 0..<frames {
                data[i] = amplitude * sin(2 * Float.pi * 440 * Float(i) / Float(rate))
            }
        }
        return buffer
    }

    // MARK: K1 — Dedicated Parakeet lane and reservation

    func testParakeetStandbyLaneSurvivesAppleSpeechSelectionAndMemoryPressure() async throws {
        var firePressure: (@MainActor () -> Void)?
        let calls = CallLog()
        let store = VoiceModelStore(
            selection: .best,
            root: root,
            loader: { kind, _ in
                calls.append("load:\(kind.rawValue)")
                return { _, lang in
                    calls.append("decode:\(kind.rawValue):\(lang)")
                    return .text("from-\(kind.rawValue)")
                }
            },
            isDownloaded: { kind, _ in kind != .appleOnly },
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            memoryPressureObserver: { handler in
                firePressure = handler
                return {}
            }
        )

        // Prepare Cohere for dictation and Parakeet separately for standby.
        store.prepare()
        await store.waitForPreparation()
        XCTAssertEqual(store.selection, .best)
        XCTAssertTrue(store.isLoaded(.best))

        let reservation = store.reserveParakeetForStandby()
        store.prepareParakeetForStandby()
        await store.waitForParakeetStandbyPreparation()

        XCTAssertEqual(store.selection, .best, "standby preparation must not alter dictation selection")
        XCTAssertTrue(store.isLoaded(.parakeetV3))
        XCTAssertEqual(store.standbyStatus(forLocaleIdentifier: "pl-PL"), .ready)

        // Switching dictation to Apple Speech drops Cohere, keeps reserved Parakeet alive.
        store.select(.appleOnly)
        XCTAssertFalse(store.isReady, "dictation sees Apple Only as before")
        XCTAssertFalse(store.isLoaded(.best))
        XCTAssertTrue(store.isLoaded(.parakeetV3), "reserved Parakeet survives selecting Apple Speech")

        // Memory pressure also preserves reserved Parakeet.
        firePressure?()
        XCTAssertTrue(store.isLoaded(.parakeetV3), "reserved Parakeet survives memory pressure")

        // Standby transcribes through Parakeet even while dictation is Apple Only.
        let outcome = await store.transcribeForStandby([Float](repeating: 0.1, count: 8_000), localeIdentifier: "pl-PL")
        XCTAssertEqual(outcome, .text("from-parakeetV3"))

        // Releasing the reservation lets memory pressure evict Parakeet as before.
        store.releaseParakeetForStandby(reservation)
        firePressure?()
        XCTAssertFalse(store.isLoaded(.parakeetV3))
        XCTAssertEqual(store.standbyStatus(forLocaleIdentifier: "pl-PL"), .notLoaded)
    }

    func testMissingModelAndUnsupportedLanguageAreExplicitNeverFallingBack() async {
        let store = VoiceModelStore(
            selection: .best,
            root: root,
            decoder: { _, _ in .text("cohere-should-never-run") },
            isDownloaded: { kind, _ in kind == .best },
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            observeMemoryPressure: false
        )
        XCTAssertTrue(store.isReady, "Cohere is loaded for dictation")

        // Parakeet is NOT downloaded -> explicit .notDownloaded / .modelNotDownloaded, NEVER Cohere or Apple.
        XCTAssertEqual(store.standbyStatus(forLocaleIdentifier: "pl-PL"), .notDownloaded)
        let missing = await store.transcribeForStandby([Float](repeating: 0.1, count: 8_000), localeIdentifier: "pl-PL")
        XCTAssertEqual(missing, .modelNotDownloaded)

        // Unsupported language (Japanese) -> explicit .unsupportedLanguage even if Parakeet were loaded.
        let loadedStore = VoiceModelStore(
            selection: .appleOnly,
            root: root,
            parakeetDecoder: { _, _ in .text("parakeet") },
            isDownloaded: { kind, _ in kind == .parakeetV3 },
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            observeMemoryPressure: false
        )
        XCTAssertEqual(loadedStore.standbyStatus(forLocaleIdentifier: "ja-JP"), .unsupportedLanguage("ja-JP"))
        let unsupported = await loadedStore.transcribeForStandby([Float](repeating: 0.1, count: 8_000), localeIdentifier: "ja-JP")
        XCTAssertEqual(unsupported, .unsupportedLanguage("ja-JP"))
    }

    func testStandbyPadsShortAudioAboveFluidAudioMinimum() async {
        let received = SampleCountBox()
        let store = VoiceModelStore(
            selection: .appleOnly,
            root: root,
            parakeetDecoder: { samples, _ in
                received.counts.append(samples.count)
                return .text("nie")
            },
            isDownloaded: { kind, _ in kind == .parakeetV3 },
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            observeMemoryPressure: false
        )

        // 0.15 s (2,400 samples) is below FluidAudio's 0.3 s guard -> must be padded to 0.5 s (8,000 samples).
        let outcome = await store.transcribeForStandby([Float](repeating: 0.2, count: 2_400), localeIdentifier: "pl-PL")
        XCTAssertEqual(outcome, .text("nie"))
        XCTAssertEqual(received.counts, [8_000])
    }

    // MARK: Silence efficiency & K3 (two commands on one open stream + zeroing)

    func testQuietNoiseRunsZeroConversionsZeroLevelUpdatesAndZeroDecodes() throws {
        let calls = CallLog()
        let store = VoiceModelStore(
            selection: .appleOnly,
            root: root,
            parakeetDecoder: { _, _ in
                calls.append("decode")
                return .text("should-never-run")
            },
            isDownloaded: { kind, _ in kind == .parakeetV3 },
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            observeMemoryPressure: false
        )
        let clock = TestClock()
        let session = StandbySession(voiceModel: store, now: { clock.now })
        let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)
        XCTAssertEqual(session.start(localeIdentifier: "pl-PL"), .ready)
        XCTAssertTrue(session.isActive)
        XCTAssertFalse(store.capturing, "standby uses its own flag, never VoiceModelStore.capturing")

        // 60 s (600 x 100 ms) of steady -45 dBFS noise (rms ~= 0.005623, not zeros).
        let rms45: Float = pow(10, -45.0 / 20.0)
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        for _ in 0..<600 {
            clock.advance(0.1)
            sink.consume(try pcmBuffer(amplitude: rms45, noise: true, seed: &seed))
        }

        XCTAssertEqual(calls.count, 0)
        XCTAssertEqual(sink.activity.voicedWindows, 0)
        XCTAssertEqual(session.recorder.conversionsPerformed, 0, "no AVAudioConverter work during silence")
        XCTAssertEqual(sink.levelUpdatesDispatched, 0, "no 20 Hz UI updates during silence")

        session.stop()
        XCTAssertFalse(session.recorder.containsNonZeroSamples)
        XCTAssertFalse(sink.preRollContainsNonZeroSamples)
    }

    func testTwoCommandsInARowOnOneOpenStreamZeroSamplesBetweenUtterances() async throws {
        let scripted = ScriptedReplies([
            .text("Hej Hyperglide, otwórz"),
            .text("Hej Hyperglide, otwórz Notatki"),
            .text("Hej Hyperglide, pokaż"),
            .text("Hej Hyperglide, pokaż półkę"),
        ])
        let store = VoiceModelStore(
            selection: .appleOnly,
            root: root,
            parakeetDecoder: { _, _ in scripted.next() },
            isDownloaded: { kind, _ in kind == .parakeetV3 },
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            observeMemoryPressure: false
        )

        let clock = TestClock()
        let session = StandbySession(voiceModel: store, now: { clock.now })
        var commands: [String] = []
        session.onEvent = { event in
            if case .command(let cmd) = event { commands.append(cmd) }
        }
        let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)
        let initialRecording = session.recorder.recording
        XCTAssertEqual(session.start(localeIdentifier: "pl-PL"), .ready)

        var seed: UInt64 = 42
        let noiseAmp: Float = pow(10, -45.0 / 20.0)

        func feed(seconds: Double, speech: Bool) async throws {
            let buffers = Int((seconds * 10).rounded())
            for _ in 0..<buffers {
                clock.advance(0.1)
                let buf = try pcmBuffer(amplitude: speech ? 0.35 : noiseAmp, noise: !speech, seed: &seed)
                sink.consume(buf)
                await session.waitForActiveDecode()
            }
        }

        // Command 1
        try await feed(seconds: 0.6, speech: false)
        try await feed(seconds: 2.0, speech: true)
        try await feed(seconds: 0.8, speech: false)
        XCTAssertEqual(commands, ["otwórz Notatki"])
        XCTAssertFalse(session.recorder.containsNonZeroSamples, "samples must be genuinely zeroed after command 1")
        XCTAssertEqual(session.recorder.recording, initialRecording, "open sink recording token must not change")

        // Command 2 on the exact same open sink
        try await feed(seconds: 0.6, speech: false)
        try await feed(seconds: 2.0, speech: true)
        try await feed(seconds: 0.8, speech: false)
        XCTAssertEqual(commands, ["otwórz Notatki", "pokaż półkę"])
        XCTAssertFalse(session.recorder.containsNonZeroSamples, "samples must be genuinely zeroed after command 2")
        XCTAssertEqual(session.recorder.recording, initialRecording)

        // Stop zeroes both recorder and pre-roll.
        session.stop()
        XCTAssertFalse(session.recorder.containsNonZeroSamples)
        XCTAssertFalse(sink.preRollContainsNonZeroSamples)

        // W2 (ticket 09 audit): Feeding 3 s of speech into an open sink AFTER stop() must record NOTHING!
        let conversionsAtStop = session.recorder.conversionsPerformed
        try await feed(seconds: 3.0, speech: true)
        XCTAssertFalse(session.recorder.containsNonZeroSamples, "no speech may enter 35 s buffer after stop()")
        XCTAssertFalse(sink.preRollContainsNonZeroSamples, "no speech may enter pre-roll after stop()")
        XCTAssertEqual(session.recorder.conversionsPerformed, conversionsAtStop, "no conversions after stop()")
    }

    // MARK: K4 — Library log silencing and no PerfTrace writes

    func testFluidAudioLoggingIsSilencedAndPerfTraceReceivesNoStandbyRows() throws {
        let traceFile = root.appendingPathComponent("perf.jsonl")
        let perf = PerfTrace(file: traceFile, isEnabled: { true })
        let store = VoiceModelStore(
            selection: .appleOnly,
            root: root,
            parakeetDecoder: { _, _ in .text("tajne hasło użytkownika") },
            isDownloaded: { kind, _ in kind == .parakeetV3 },
            perf: perf,
            observeMemoryPressure: false
        )

        XCTAssertGreaterThanOrEqual(AppLogger.minimumLevel, .warning)
        XCTAssertFalse(AppLogger.mirrorsToConsole)

        let clock = TestClock()
        let session = StandbySession(voiceModel: store, now: { clock.now })
        let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)
        _ = session.start(localeIdentifier: "pl-PL")

        var seed: UInt64 = 99
        sink.consume(try pcmBuffer(amplitude: 0.005, noise: true, seed: &seed))
        sink.consume(try pcmBuffer(amplitude: 0.3, noise: false, seed: &seed))
        perf.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: traceFile.path), "standby must not write PerfTrace rows")
    }
}

private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var count: Int { lock.withLock { entries.count } }
    func append(_ entry: String) { lock.withLock { entries.append(entry) } }
}

private final class SampleCountBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _counts: [Int] = []
    var counts: [Int] {
        get { lock.withLock { _counts } }
        set { lock.withLock { _counts = newValue } }
    }
}

private final class ScriptedReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [ModelTranscriptOutcome]
    init(_ replies: [ModelTranscriptOutcome]) { self.replies = replies }
    func next() -> ModelTranscriptOutcome {
        lock.withLock { replies.isEmpty ? .text("") : replies.removeFirst() }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval = 0
    var now: TimeInterval { lock.withLock { current } }
    func advance(_ delta: TimeInterval) { lock.withLock { current += delta } }
}
