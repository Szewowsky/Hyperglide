import AVFoundation
import Darwin
import FluidAudio
import GlideCore
import XCTest
@testable import Glide

/// Manual real-Parakeet calibration and Odbiór C evaluation harness for Ticket 09.
/// Gated behind environment variables so default `swift test` never requires a downloaded model:
/// - `HG_P10_09_CALIBRATE=1`: runs calibration recordings in `HG_P10_09_DATA_DIR/calibration` (default `/private/tmp/hyperglide-p10-09`),
///   or in another set folder named by `HG_P10_09_CALIBRATE_SET`; `HG_P10_09_NOISE` changes the noise mixed in
/// - `HG_P10_09_EVAL=1`: runs full Odbiór C evaluation in `HG_P10_09_DATA_DIR/eval`
/// - `HG_P10_09_MODELS_ROOT`: read-only path to the directory containing `parakeet-tdt-0.6b-v3`
///   (defaults to `VoiceModelStore.modelsRoot`, useful when `t.sh` sandboxes `HOME`).
@MainActor
final class StandbyRecordingsBenchmarkTests: XCTestCase {
    private struct ManifestEntry: Decodable {
        let id: String
        let file: String
        let locale: String
        let text: String
        let expected: String // "wake", "wakeOnly", "reject", "short"
        let snrDB: Double?
        let voice: String?
        let rate: Int?
        let note: String?
    }

    private struct EvalResult {
        let entry: ManifestEntry
        let commands: [String]
        let wakeOnlyCount: Int
        let decodeCount: Int
        let transcripts: [String]
        let passed: Bool
    }

    private static var dataRoot: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_P10_09_DATA_DIR"] ?? "/private/tmp/hyperglide-p10-09")
    }

    private static var modelsRoot: URL {
        if let explicit = ProcessInfo.processInfo.environment["HG_P10_09_MODELS_ROOT"], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        return VoiceModelStore.modelsRoot
    }

    // MARK: - Calibration run (ONLY calibration set)

    func testCalibrationSetWithRealParakeet() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HG_P10_09_CALIBRATE"] == "1",
                          "manual calibration run; set HG_P10_09_CALIBRATE=1")
        let set = ProcessInfo.processInfo.environment["HG_P10_09_CALIBRATE_SET"] ?? "calibration"
        let calDir = Self.dataRoot.appendingPathComponent(set, isDirectory: true)
        let manifestURL = calDir.appendingPathComponent("manifest.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: manifestURL.path),
                          "generate calibration set first at \(calDir.path)")
        let store = try await Self.loadRealParakeetStore()
        let entries = try JSONDecoder().decode([ManifestEntry].self, from: Data(contentsOf: manifestURL))

        print("=== CALIBRATION RUN \(set) (\(entries.count) clips) ===")
        var wakeTotal = 0, wakePass = 0, rejectTotal = 0, rejectPass = 0
        for entry in entries {
            let result = try await Self.evaluateClip(entry, in: calDir, store: store)
            if entry.expected == "wake" || entry.expected == "wakeOnly" {
                wakeTotal += 1
                if result.passed { wakePass += 1 }
            } else if entry.expected == "reject" {
                rejectTotal += 1
                if result.passed { rejectPass += 1 }
            }
            let status = result.passed ? "PASS" : "MISS"
            print("CAL [\(status)] \(entry.id) (\(entry.locale), snr=\(entry.snrDB.map { String(format: "%.0f", $0) } ?? "clean")) expected=\(entry.expected) decodes=\(result.decodeCount) cmds=\(result.commands) wakeOnly=\(result.wakeOnlyCount) heard=\(result.transcripts)")
        }
        print("=== CALIBRATION SUMMARY: wake \(wakePass)/\(wakeTotal), reject \(rejectPass)/\(rejectTotal) ===")

        // Also test short isolated words ("nie", "stop", "no") directly through Parakeet with padding.
        let shortDir = calDir.appendingPathComponent("short", isDirectory: true)
        let shortManifest = shortDir.appendingPathComponent("manifest.json")
        if FileManager.default.fileExists(atPath: shortManifest.path) {
            let shortEntries = try JSONDecoder().decode([ManifestEntry].self, from: Data(contentsOf: shortManifest))
            print("=== CALIBRATION SHORT WORDS (\(shortEntries.count) clips) ===")
            for entry in shortEntries {
                let (samples, rate) = try Self.readMonoFloat(shortDir.appendingPathComponent(entry.file))
                let resampled = try Self.resampleTo16k(samples, fromRate: rate)
                let outcome = await store.transcribeForStandby(resampled, localeIdentifier: entry.locale, timeout: .seconds(5))
                print("SHORT \(entry.id) (\(String(format: "%.2f", Double(resampled.count) / 16_000.0))s) ref='\(entry.text)' -> \(outcome)")
            }
        }
    }

    // MARK: - Raw transcript dump (calibration sets only)

    /// Writes what Parakeet hears in several windows of every clip, so matching
    /// rules can be compared on the same transcripts. `HG_P10_09_DUMP`: comma-separated set folders.
    func testDumpRawTranscriptsWithRealParakeet() async throws {
        let sets = (ProcessInfo.processInfo.environment["HG_P10_09_DUMP"] ?? "").split(separator: ",").map(String.init)
        try XCTSkipUnless(!sets.isEmpty, "manual transcript dump; set HG_P10_09_DUMP=calibration4,eval")
        let store = try await Self.loadRealParakeetStore()
        for set in sets {
            let dir = Self.dataRoot.appendingPathComponent(set, isDirectory: true)
            let entries = try JSONDecoder().decode([ManifestEntry].self,
                                                   from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
            var rows: [[String: Any]] = []
            for entry in entries {
                let capture = CapturingTranscriber()
                _ = try await Self.evaluateClip(entry, in: dir, store: store, transcriber: capture)
                var row: [String: Any] = ["id": entry.id, "locale": entry.locale, "text": entry.text,
                                          "expected": entry.expected, "voice": entry.voice ?? "", "rate": entry.rate ?? 0,
                                          "snr": entry.snrDB ?? 0, "lengths": capture.calls.map(\.count)]
                for (name, samples) in zip(["prefix", "full"], capture.calls) {
                    let limit = name == "prefix" ? 31_200 : samples.count // a prefix stays below 1.95 s
                    let variants: [(String, [Float])] = [
                        ("same", samples),
                        ("later", Array(samples.dropFirst(2_400))),
                        ("short", Array(samples.prefix(22_400))),
                        ("quietTail", Array((samples + [Float](repeating: 0, count: 3_200)).prefix(limit))),
                    ]
                    for (variant, audio) in variants {
                        if name == "full", variant == "short" { continue }
                        let text = await store.transcribeForStandby(audio, localeIdentifier: entry.locale, timeout: .seconds(10))
                        row["\(name).\(variant)"] = Self.words(text)
                    }
                }
                rows.append(row)
            }
            let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: Self.dataRoot.appendingPathComponent("dump-\(set).json"))
            print("DUMP \(set): \(rows.count) clips")
        }
    }

    private static func words(_ outcome: StandbyTranscriptOutcome) -> String {
        if case .text(let text) = outcome { return text }
        return "<\(outcome)>"
    }

    // MARK: - Full Odbiór C Evaluation (disjoint eval set)

    func testOdbiorCFullEvaluationWithRealParakeet() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HG_P10_09_EVAL"] == "1",
                          "manual Odbiór C evaluation; set HG_P10_09_EVAL=1")
        let subdir = ProcessInfo.processInfo.environment["HG_P10_09_EVAL_SUBDIR"] ?? "eval"
        let evalDir = Self.dataRoot.appendingPathComponent(subdir, isDirectory: true)
        let manifestURL = evalDir.appendingPathComponent("manifest.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: manifestURL.path),
                          "generate eval set first at \(evalDir.path)")
        let store = try await Self.loadRealParakeetStore()

        print("=== ODBIÓR C EVALUATION START (\(subdir)) ===")

        // 1 & 2. Wake PL (20: 10 clean + 10 noisy) & Wake EN (20: 10 clean + 10 noisy)
        let entries = try JSONDecoder().decode([ManifestEntry].self, from: Data(contentsOf: manifestURL))
        let wakePL = entries.filter { $0.id.contains("wake-pl-") }
        let wakeEN = entries.filter { $0.id.contains("wake-en-") }
        let similar = entries.filter { $0.id.contains("sim-") }

        var plPass = 0, enPass = 0, simFalseWake = 0
        var plMisses: [String] = [], enMisses: [String] = [], simMisses: [String] = []

        for entry in wakePL {
            let res = try await Self.evaluateClip(entry, in: evalDir, store: store)
            if res.passed { plPass += 1 } else {
                plMisses.append("\(entry.id) [\(entry.snrDB.map { "\($0)dB" } ?? "clean")] ref='\(entry.text)' heard=\(res.transcripts) cmds=\(res.commands)")
            }
        }
        for entry in wakeEN {
            let res = try await Self.evaluateClip(entry, in: evalDir, store: store)
            if res.passed { enPass += 1 } else {
                enMisses.append("\(entry.id) [\(entry.snrDB.map { "\($0)dB" } ?? "clean")] ref='\(entry.text)' heard=\(res.transcripts) cmds=\(res.commands)")
            }
        }
        for entry in similar {
            let res = try await Self.evaluateClip(entry, in: evalDir, store: store)
            if !res.passed {
                simFalseWake += 1
                simMisses.append("\(entry.id) ref='\(entry.text)' heard=\(res.transcripts) cmds=\(res.commands) wakeOnly=\(res.wakeOnlyCount)")
            }
        }

        print("RESULT wake_pl: \(plPass)/\(wakePL.count) (threshold >= 19/20) -> \(plPass >= 19 ? "PASS" : "FAIL")")
        for m in plMisses { print("  MISS PL: \(m)") }
        print("RESULT wake_en: \(enPass)/\(wakeEN.count) (threshold >= 19/20) -> \(enPass >= 19 ? "PASS" : "FAIL")")
        for m in enMisses { print("  MISS EN: \(m)") }
        print("RESULT similar_30: \(simFalseWake) false wakes of \(similar.count) (threshold 0) -> \(simFalseWake == 0 ? "PASS" : "FAIL")")
        for m in simMisses { print("  MISS SIM: \(m)") }
        XCTAssertGreaterThanOrEqual(plPass, 19, "wake_pl failed threshold: \(plPass)/\(wakePL.count)")
        XCTAssertGreaterThanOrEqual(enPass, 19, "wake_en failed threshold: \(enPass)/\(wakeEN.count)")
        XCTAssertEqual(simFalseWake, 0, "similar_30 failed threshold: \(simFalseWake) false wakes")

        // Groups counted apart from the thresholds (robot voices, foreign accents, ...), when the set has them.
        let info = Dictionary(grouping: entries.filter { $0.id.contains("info-") }) {
            $0.id.split(separator: "-").dropLast().joined(separator: "-")
        }
        for (group, members) in info.sorted(by: { $0.key < $1.key }) {
            var misses: [String] = []
            for entry in members {
                let res = try await Self.evaluateClip(entry, in: evalDir, store: store)
                if !res.passed { misses.append("\(entry.id) \(entry.voice ?? "") ref='\(entry.text)' heard=\(res.transcripts) cmds=\(res.commands)") }
            }
            print("INFO \(group): \(members.count - misses.count)/\(members.count) as expected (outside the thresholds)")
            for m in misses { print("  INFO MISS: \(m)") }
        }

        // 4. 30 min synthetic speech PL + EN without wake phrase (>= 150 sentences, pauses >= 0.7 s)
        let speechManifestURL = evalDir.appendingPathComponent("speech30m/manifest.json")
        if FileManager.default.fileExists(atPath: speechManifestURL.path) {
            let speechEntries = try JSONDecoder().decode([ManifestEntry].self, from: Data(contentsOf: speechManifestURL))
            var totalSeconds: Double = 0
            var totalFalseWakes = 0
            var totalDecodes = 0
            var speechMisses: [String] = []

            // Group by language (pl vs en) so every PL and EN accent runs on its language stream.
            for (prefix, locale) in [("pl", "pl-PL"), ("en", "en-US")] {
                let subset = speechEntries.filter { $0.locale.lowercased().hasPrefix(prefix) }
                guard !subset.isEmpty else { continue }
                let spy = SpyTranscriber(inner: store)
                let clock = BenchmarkClock()
                let recorder = UtteranceRecorder()
                let session = StandbySession(voiceModel: store, recorder: recorder, transcriber: spy, now: { clock.now })
                let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)

                var streamFalseWakes = 0
                var currentClipID = ""
                session.onEvent = { event in
                    switch event {
                    case .command(let cmd):
                        streamFalseWakes += 1
                        speechMisses.append("\(currentClipID): command='\(cmd)' heard=\(spy.lastTranscripts(2))")
                    case .wakeOnlyDetected:
                        streamFalseWakes += 1
                        speechMisses.append("\(currentClipID): wakeOnly heard=\(spy.lastTranscripts(2))")
                    default:
                        break
                    }
                }
                XCTAssertEqual(session.start(localeIdentifier: locale), .ready)

                var seed: UInt64 = locale == "pl-PL" ? 101 : 202
                let floorRMS: Float = pow(10, -45.0 / 20.0)
                // Initial 1.0 s room noise
                try await Self.feedNoise(seconds: 1.0, rms: floorRMS, rate: 48_000, sink: sink,
                                         clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })
                totalSeconds += 1.0

                for item in subset {
                    currentClipID = item.id
                    let clipURL = evalDir.appendingPathComponent("speech30m").appendingPathComponent(item.file)
                    let (samples, rate) = try Self.readMonoFloat(clipURL)
                    let mixed = Self.mixNoise(samples, floorRMS: floorRMS, seed: &seed)
                    try await Self.feedSamples(mixed, rate: rate, sink: sink, clock: clock,
                                               wait: { await session.waitForActiveDecode() })
                    totalSeconds += Double(samples.count) / rate
                    // 0.9 s gap (>= 0.7 s requirement)
                    try await Self.feedNoise(seconds: 0.9, rms: floorRMS, rate: rate, sink: sink,
                                             clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })
                    totalSeconds += 0.9
                }
                totalDecodes += session.engine.decodeCount
                session.stop()
                totalFalseWakes += streamFalseWakes
            }
            print("RESULT speech_30m: \(speechEntries.count) sentences, \(String(format: "%.1f", totalSeconds / 60.0)) min (\(String(format: "%.1f", totalSeconds)) s), \(totalDecodes) decodes, \(totalFalseWakes) false wakes (threshold 0, >=30m, >=150 sentences) -> \((totalFalseWakes == 0 && totalSeconds >= 1800 && speechEntries.count >= 150) ? "PASS" : "FAIL")")
            for m in speechMisses { print("  MISS SPEECH30M: \(m)") }
            XCTAssertEqual(totalFalseWakes, 0, "speech_30m had \(totalFalseWakes) false wakes")
            XCTAssertGreaterThanOrEqual(totalSeconds, 1800, "speech_30m under 30 min")
            XCTAssertGreaterThanOrEqual(speechEntries.count, 150, "speech_30m under 150 sentences")
        }

        // 5. 10 min quiet noise at -45 dBFS (not zeros), measure CPU time < 6 s
        do {
            let clock = BenchmarkClock()
            let session = StandbySession(voiceModel: store, now: { clock.now })
            let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)
            XCTAssertEqual(session.start(localeIdentifier: "pl-PL"), .ready)

            // Pre-generate 20 distinct 100 ms buffers of -45 dBFS noise at 48 kHz so we measure ONLY our sink processing, not RNG!
            let rms45: Float = pow(10, -45.0 / 20.0)
            var seed: UInt64 = 0xDEADBEEF
            let noiseBuffers = try (0..<20).map { _ in try Self.makeNoiseBuffer(rms: rms45, frames: 4_800, rate: 48_000, seed: &seed) }

            let cpuBefore = Self.processCPUTimeSeconds()
            for i in 0..<6_000 { // 600 s = 10 min
                clock.advance(0.1)
                sink.consume(noiseBuffers[i % noiseBuffers.count])
            }
            let cpuElapsed = Self.processCPUTimeSeconds() - cpuBefore

            let ok = session.engine.decodeCount == 0
                && session.recorder.conversionsPerformed == 0
                && sink.levelUpdatesDispatched == 0
                && cpuElapsed < 6.0
            print("RESULT quiet_noise_10m: decodes=\(session.engine.decodeCount), conversions=\(session.recorder.conversionsPerformed), levelUpdates=\(sink.levelUpdatesDispatched), cpu=\(String(format: "%.3f", cpuElapsed)) s (threshold < 6.0 s, 0 decodes, 0 conversions, 0 levelUpdates) -> \(ok ? "PASS" : "FAIL")")
            XCTAssertTrue(ok, "quiet_noise_10m failed threshold")
            session.stop()
        }

        // 6. 60 s continuous speech without pauses and without wake phrase
        let contURL = evalDir.appendingPathComponent("continuous60s.wav")
        if FileManager.default.fileExists(atPath: contURL.path) {
            let (samples, rate) = try Self.readMonoFloat(contURL)
            let clock = BenchmarkClock()
            let session = StandbySession(voiceModel: store, now: { clock.now })
            var events: [StandbyEvent] = []
            session.onEvent = { events.append($0) }
            let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)
            XCTAssertEqual(session.start(localeIdentifier: "pl-PL"), .ready)

            var seed: UInt64 = 777
            let floorRMS: Float = pow(10, -45.0 / 20.0)
            try await Self.feedNoise(seconds: 1.0, rms: floorRMS, rate: rate, sink: sink,
                                     clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })
            let mixed = Self.mixNoise(samples, floorRMS: floorRMS, seed: &seed)
            try await Self.feedSamples(mixed, rate: rate, sink: sink, clock: clock,
                                       wait: { await session.waitForActiveDecode() })
            try await Self.feedNoise(seconds: 1.0, rms: floorRMS, rate: rate, sink: sink,
                                     clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })

            let decodes = session.engine.decodeCount
            let wakes = events.filter { if case .command = $0 { return true } else if case .wakeOnlyDetected = $0 { return true } else { return false } }.count
            let ok = decodes <= 1 && wakes == 0 && (Double(samples.count) / rate) >= 60.0
            print("RESULT continuous_60s: duration=\(String(format: "%.1f", Double(samples.count) / rate)) s, decodes=\(decodes), wakes=\(wakes) (threshold <= 1 decode, 0 wakes) -> \(ok ? "PASS" : "FAIL")")
            XCTAssertTrue(ok, "continuous_60s failed threshold: decodes=\(decodes), wakes=\(wakes)")
            session.stop()
        }

        // 7. Two commands in a row on ONE open stream (PL) + sample zeroing verification
        do {
            let twoPL = Array(wakePL.prefix(2))
            if twoPL.count == 2 {
                let clock = BenchmarkClock()
                let session = StandbySession(voiceModel: store, now: { clock.now })
                var commands: [String] = []
                session.onEvent = { if case .command(let cmd) = $0 { commands.append(cmd) } }
                let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)
                let initialRec = session.recorder.recording
                XCTAssertEqual(session.start(localeIdentifier: "pl-PL"), .ready)

                var seed: UInt64 = 555
                let floorRMS: Float = pow(10, -45.0 / 20.0)
                try await Self.feedNoise(seconds: 1.0, rms: floorRMS, rate: 48_000, sink: sink,
                                         clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })

                var zeroedAfterFirst = false
                for (idx, item) in twoPL.enumerated() {
                    let (samples, rate) = try Self.readMonoFloat(evalDir.appendingPathComponent(item.file))
                    let mixed = Self.mixNoise(samples, floorRMS: floorRMS, seed: &seed)
                    try await Self.feedSamples(mixed, rate: rate, sink: sink, clock: clock,
                                               wait: { await session.waitForActiveDecode() })
                    try await Self.feedNoise(seconds: 1.2, rms: floorRMS, rate: rate, sink: sink,
                                             clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })
                    if idx == 0 {
                        zeroedAfterFirst = !session.recorder.containsNonZeroSamples
                    }
                }
                let sameRecording = session.recorder.recording == initialRec
                let zeroedAfterSecond = !session.recorder.containsNonZeroSamples
                let ok = commands.count == 2 && zeroedAfterFirst && zeroedAfterSecond && sameRecording
                print("RESULT two_commands_in_a_row: commands=\(commands), zeroedAfter1=\(zeroedAfterFirst), zeroedAfter2=\(zeroedAfterSecond), sameRecording=\(sameRecording) -> \(ok ? "PASS" : "FAIL")")
                XCTAssertTrue(ok, "two_commands_in_a_row failed")
                session.stop()
            }
        }

        // 8. Logs check (K4)
        do {
            let logOK = AppLogger.minimumLevel >= .warning && !AppLogger.mirrorsToConsole
            print("RESULT logs_silenced: minimumLevel=\(AppLogger.minimumLevel), mirrorsToConsole=\(AppLogger.mirrorsToConsole) -> \(logOK ? "PASS" : "FAIL")")
            XCTAssertTrue(logOK, "logs_silenced failed")
        }

        print("=== ODBIÓR C EVALUATION END ===")
    }

    // MARK: - Helpers

    private static func loadRealParakeetStore() async throws -> VoiceModelStore {
        let root = modelsRoot
        try XCTSkipUnless(VoiceModelStore.downloaded(.parakeetV3, root: root),
                          "Parakeet v3 not found at \(root.path)")
        let store = VoiceModelStore(selection: .appleOnly, root: root, observeMemoryPressure: false)
        _ = store.reserveParakeetForStandby()
        store.prepareParakeetForStandby(allowDownload: false)
        await store.waitForParakeetStandbyPreparation()
        guard store.isLoaded(.parakeetV3) else {
            throw XCTSkip("Parakeet failed to load from \(root.path)")
        }
        return store
    }

    private static func evaluateClip(_ entry: ManifestEntry, in dir: URL, store: VoiceModelStore,
                                     transcriber: StandbyTranscribing? = nil) async throws -> EvalResult {
        let url = dir.appendingPathComponent(entry.file)
        let (samples, rate) = try readMonoFloat(url)
        let clock = BenchmarkClock()
        let recorder = UtteranceRecorder()
        let spy = SpyTranscriber(inner: store)
        let session = StandbySession(voiceModel: store, recorder: recorder, transcriber: transcriber ?? spy, now: { clock.now })
        let sink = session.makeAudioSink(now: { clock.now }, deliverActivitySynchronously: true)

        var commands: [String] = []
        var wakeOnlyCount = 0
        session.onEvent = { event in
            switch event {
            case .command(let cmd): commands.append(cmd)
            case .wakeOnlyDetected: wakeOnlyCount += 1
            default: break
            }
        }
        XCTAssertEqual(session.start(localeIdentifier: entry.locale), .ready)

        var seed: UInt64 = stableSeed(for: entry.id + (ProcessInfo.processInfo.environment["HG_P10_09_NOISE"] ?? ""))
        let speechRMS = rms(of: samples)
        let noiseRMS: Float
        if let snr = entry.snrDB, speechRMS > 0 {
            noiseRMS = speechRMS * pow(10, Float(-snr) / 20.0)
        } else {
            noiseRMS = pow(10, -45.0 / 20.0)
        }

        // 1.0 s room noise -> speech (+ noise) -> 1.5 s room noise
        try await feedNoise(seconds: 1.0, rms: noiseRMS, rate: rate, sink: sink,
                            clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })
        let mixed = mixNoise(samples, floorRMS: noiseRMS, seed: &seed)
        try await feedSamples(mixed, rate: rate, sink: sink, clock: clock,
                              wait: { await session.waitForActiveDecode() })
        try await feedNoise(seconds: 1.5, rms: noiseRMS, rate: rate, sink: sink,
                            clock: clock, seed: &seed, wait: { await session.waitForActiveDecode() })

        let decodes = session.engine.decodeCount
        session.stop()

        let passed: Bool
        switch entry.expected {
        case "wake":
            passed = !commands.isEmpty
        case "wakeOnly":
            passed = wakeOnlyCount > 0 || !commands.isEmpty
        case "reject":
            passed = commands.isEmpty && wakeOnlyCount == 0
        default:
            passed = true
        }
        return EvalResult(entry: entry, commands: commands, wakeOnlyCount: wakeOnlyCount,
                          decodeCount: decodes, transcripts: spy.allTranscripts, passed: passed)
    }

    private static func readMonoFloat(_ url: URL) throws -> ([Float], Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        try file.read(into: buffer)
        let data = try XCTUnwrap(buffer.floatChannelData)[0]
        let samples = Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        return (samples, format.sampleRate)
    }

    private static func resampleTo16k(_ samples: [Float], fromRate: Double) throws -> [Float] {
        let inFmt = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fromRate, channels: 1, interleaved: false))
        let outFmt = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(samples.count)))
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        let converter = StreamingAudioConverter(outputFormat: outFmt)
        guard let converted = converter.convert(buf), let data = converted.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(converted.frameLength)))
    }

    private static func stableSeed(for text: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }

    private static func rms(of samples: [Float]) -> Float {
        // Compute active-speech RMS (windows above -35 dBFS) so leading/trailing silence in `say` output doesn't understate speech power.
        let window = 800
        var activePowers: [Float] = []
        for start in stride(from: 0, to: max(0, samples.count - window), by: window) {
            var power: Float = 0
            for i in start..<(start + window) { power += samples[i] * samples[i] }
            let r = (power / Float(window)).squareRoot()
            if r > 0.02 { activePowers.append(power / Float(window)) }
        }
        guard !activePowers.isEmpty else {
            let total = samples.reduce(Float(0)) { $0 + $1 * $1 }
            return samples.isEmpty ? 0 : (total / Float(samples.count)).squareRoot()
        }
        return (activePowers.reduce(0, +) / Float(activePowers.count)).squareRoot()
    }

    private static func mixNoise(_ samples: [Float], floorRMS: Float, seed: inout UInt64) -> [Float] {
        guard floorRMS > 0 else { return samples }
        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(Double(seed >> 33) / Double(1 << 31)) * 2 - 1
            out[i] = max(-1, min(1, samples[i] + unit * floorRMS * 1.7320508))
        }
        return out
    }

    private static func makeNoiseBuffer(rms: Float, frames: Int, rate: Double, seed: inout UInt64) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<frames {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(Double(seed >> 33) / Double(1 << 31)) * 2 - 1
            data[i] = unit * rms * 1.7320508
        }
        return buffer
    }

    private static func feedNoise(seconds: Double, rms: Float, rate: Double, sink: SpeechAudioSink,
                                  clock: BenchmarkClock, seed: inout UInt64,
                                  wait: () async -> Void) async throws {
        let chunk = Int((rate * 0.1).rounded())
        let count = Int((seconds * 10).rounded())
        for _ in 0..<count {
            clock.advance(0.1)
            sink.consume(try makeNoiseBuffer(rms: rms, frames: chunk, rate: rate, seed: &seed))
            await wait()
        }
    }

    private static func feedSamples(_ samples: [Float], rate: Double, sink: SpeechAudioSink,
                                    clock: BenchmarkClock, wait: () async -> Void) async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let chunk = Int((rate * 0.1).rounded())
        var offset = 0
        while offset < samples.count {
            let count = min(chunk, samples.count - offset)
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buf.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { src in
                buf.floatChannelData![0].update(from: src.baseAddress!.advanced(by: offset), count: count)
            }
            clock.advance(Double(count) / rate)
            sink.consume(buf)
            await wait()
            offset += count
        }
    }

    private static func processCPUTimeSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
        return user + sys
    }
}

@MainActor
private final class SpyTranscriber: StandbyTranscribing {
    let inner: VoiceModelStore
    private(set) var allTranscripts: [String] = []
    init(inner: VoiceModelStore) { self.inner = inner }
    func transcribeForStandby(_ samples: [Float], localeIdentifier: String, timeout: Duration) async -> StandbyTranscriptOutcome {
        let outcome = await inner.transcribeForStandby(samples, localeIdentifier: localeIdentifier, timeout: timeout)
        if case .text(let text) = outcome { allTranscripts.append(text) }
        else { allTranscripts.append("<\(outcome)>") }
        return outcome
    }
    func lastTranscripts(_ n: Int) -> [String] { Array(allTranscripts.suffix(n)) }
}

/// Keeps the audio of the prefix and of the whole utterance, and answers so that the engine goes on to read both.
@MainActor
private final class CapturingTranscriber: StandbyTranscribing {
    private(set) var calls: [[Float]] = []
    func transcribeForStandby(_ samples: [Float], localeIdentifier: String, timeout: Duration) async -> StandbyTranscriptOutcome {
        calls.append(samples)
        return .text(calls.count == 1 ? "Hej Hyperglide, x" : "")
    }
}

private final class BenchmarkClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval = 0
    var now: TimeInterval { lock.withLock { current } }
    func advance(_ delta: TimeInterval) { lock.withLock { current += delta } }
}
