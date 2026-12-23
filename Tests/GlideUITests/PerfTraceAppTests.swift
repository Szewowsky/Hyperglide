import AVFoundation
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// The app's side of `PerfTrace`: the local command router and the audio tap. No app, window or microphone is used.
@MainActor
final class PerfTraceAppTests: XCTestCase {
    private static let marker = "TAJNYMARKER7391"
    private var suite = ""
    private var folder: URL!
    private var settings: AppSettings!

    override func setUp() async throws {
        suite = "app.glide.tests.perf.\(UUID().uuidString)"
        settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!)
        settings.model = "sonnet"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("glide-perf-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        settings = nil
    }

    private var file: URL { folder.appendingPathComponent("perf.jsonl") }

    private func makeTrace(enabled: Bool = true) -> PerfTrace { PerfTrace(file: file, isEnabled: { enabled }) }

    private func makeRouter(_ perf: PerfTrace, confirm: Bool = true) -> LocalCommandRouter {
        LocalCommandRouter(settings: settings, confirm: { _ in confirm }, hideBar: {}, openSettings: {}, clearDrawings: {},
                           setRecording: { _ in }, setConversation: { _ in }, feedback: { _, _ in },
                           actions: LocalCommandActions(openT3: { draft, _ in draft ?? "" }, screenStudio: { _, _ in "ok" },
                                                        note: { _, _ in throw NoteError.noSelection }),
                           perf: perf,
                           keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false,
                                             environment: { [:] }))
    }

    private func rows(_ perf: PerfTrace) throws -> [[String: Any]] {
        perf.flush()
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        XCTAssertFalse(text.contains(Self.marker))
        return try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    /// As `AppDelegate.submitToAgent` does.
    private func say(_ text: String, to router: LocalCommandRouter, _ perf: PerfTrace, agentBusy: Bool = false) -> Bool {
        perf.submitted(voice: true, characters: text.count)
        return router.handle(text, agentBusy: agentBusy)
    }

    func testEveryLocalCommandWritesOneRow() async throws {
        let perf = makeTrace()
        let router = makeRouter(perf)
        XCTAssertTrue(say("ukryj pasek", to: router, perf))
        XCTAssertEqual(try rows(perf).count, 1)

        XCTAssertTrue(say("wpisz w T3 Code: \(Self.marker)", to: router, perf))
        XCTAssertEqual(try rows(perf).count, 1, "not before the command is done")
        await router.currentTask?.value
        XCTAssertTrue(say("zapisz zaznaczenie", to: router, perf))
        await router.currentTask?.value
        XCTAssertTrue(say("przełącz na Sonneta", to: router, perf, agentBusy: true))
        XCTAssertTrue(say("pokaż komendy", to: router, perf))
        for phrase in ["nowy wątek", "nowa rozmowa", "wyczyść historię", "zacznij od nowa"] {
            XCTAssertTrue(say(phrase, to: router, perf))
        }
        XCTAssertTrue(say("nowy wątek", to: router, perf, agentBusy: true))

        let written = try rows(perf)
        XCTAssertEqual(written.map { $0["outcome"] as? String },
                       ["done", "done", "error", "refused", "done", "done", "done", "done", "done", "refused"])
        for row in written {
            XCTAssertEqual(row["route"] as? String, "local")
            XCTAssertNotNil(row["localCommandParseMs"])
            XCTAssertNotNil(row["totalMs"])
        }
    }

    func testDeclinedRecordingIsStopped() async throws {
        let perf = makeTrace()
        let router = makeRouter(perf, confirm: false)
        XCTAssertTrue(say("rozpocznij nagrywanie", to: router, perf))
        await router.currentTask?.value
        XCTAssertEqual(try rows(perf).map { $0["outcome"] as? String }, ["stopped"])
    }

    /// Retired mode-switching phrases are no longer handled locally and stay with the agent; normal local commands
    /// still write one row each.
    func testRetiredWorkModePhraseStaysWithTheAgent() async throws {
        let perf = makeTrace()
        let router = makeRouter(perf)
        XCTAssertFalse(say("przełącz na Pokaż mi", to: router, perf))
        XCTAssertNotNil(perf.takeSubmitted(.llm), "not intercepted as a mode switch")
        XCTAssertTrue(say("dodaj marker", to: router, perf))
        await router.currentTask?.value
        XCTAssertEqual(try rows(perf).map { $0["outcome"] as? String }, ["done"])
    }

    /// A model choice waits for the one activation rule: one row each, when it ends (activated, refused, cancelled).
    func testModelChoiceWritesOneRowWhenItsCheckEnds() async throws {
        let perf = makeTrace()
        let router = makeRouter(perf)
        let check = HeldCheck()
        settings.modelReadinessCheck = { _, _ in try await check.wait() }

        XCTAssertTrue(say("zmień model na opus", to: router, perf))
        for _ in 0..<200 where !check.isWaiting { await Task.yield() }
        XCTAssertEqual(try rows(perf).count, 0, "not before the check answers")
        check.answer(nil)
        await router.currentTask?.value
        XCTAssertEqual(settings.model, "opus")

        XCTAssertTrue(say("wróć do Sonneta", to: router, perf))
        for _ in 0..<200 where !check.isWaiting { await Task.yield() }
        check.answer("Brak sesji")
        await router.currentTask?.value

        XCTAssertTrue(say("wróć do Sonneta", to: router, perf))
        for _ in 0..<200 where !check.isWaiting { await Task.yield() }
        settings.cancelModelSelection() // The bar's Cancel.
        await router.currentTask?.value
        XCTAssertFalse(router.isBusy)
        check.answer(nil)

        XCTAssertTrue(say("wróć do Sonneta", to: router, perf))
        for _ in 0..<200 where !check.isWaiting { await Task.yield() }
        router.cancel() // Stop.
        await router.currentTask?.value
        check.answer(nil)
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(try rows(perf).map { $0["outcome"] as? String }, ["done", "refused", "stopped", "stopped"])
        XCTAssertEqual(settings.model, "opus")
    }

    func testFreeTextStaysWithTheAgent() throws {
        let perf = makeTrace()
        XCTAssertFalse(say("jaka będzie pogoda", to: makeRouter(perf), perf))
        XCTAssertEqual(try rows(perf).count, 0)
        XCTAssertNotNil(perf.takeSubmitted(.llm), "still waiting for the agent")
    }

    func testNothingIsWrittenWhenTurnedOff() throws {
        let perf = makeTrace(enabled: false)
        XCTAssertTrue(say("ukryj pasek", to: makeRouter(perf), perf))
        perf.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testTheFirstBufferFromTheTapIsMarked() throws {
        let perf = makeTrace()
        let sink = SpeechAudioSink(recorder: nil, perf: perf, levelHandler: { _ in })
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        buffer.frameLength = 1600
        perf.beginCapture(.ptt)
        perf.mark(.hotkeyDown)
        sink.consume(buffer)
        perf.deliver(perf.utteranceEnded(.ptt)) { _ = say("ukryj pasek", to: makeRouter(perf), perf) }
        XCTAssertNotNil(try rows(perf).first?["audioFirstBufferMs"])
        XCTAssertFalse(sink.silence.isFinite, "silence only: no voice was ever heard")
    }

    func testTheFirstSampleIsTimedByWhenItWasRecordedNotDelivered() throws {
        let perf = makeTrace()
        perf.beginCapture(.ptt)
        perf.mark(.hotkeyDown)
        let sink = SpeechAudioSink(recorder: nil, perf: perf, levelHandler: { _ in })
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        let recorded = AVAudioTime(hostTime: mach_absolute_time())
        Thread.sleep(forTimeInterval: 0.1) // The tap fills its buffer.
        sink.consume(buffer, capturedAt: SpeechAudioSink.uptime(of: recorded))
        perf.deliver(perf.utteranceEnded(.ptt)) { _ = say("ukryj pasek", to: makeRouter(perf), perf) }

        let row = try XCTUnwrap(rows(perf).first)
        let sample = try XCTUnwrap((row["audioFirstSampleMs"] as? NSNumber)?.doubleValue)
        let delivered = try XCTUnwrap((row["audioFirstBufferMs"] as? NSNumber)?.doubleValue)
        XCTAssertGreaterThanOrEqual(delivered - sample, 99)
        XCTAssertNil(SpeechAudioSink.uptime(of: AVAudioTime(sampleTime: 0, atRate: 48_000)), "no host time, no field")
    }
}

/// One readiness check at a time, answered by the test.
@MainActor
private final class HeldCheck {
    private var pending: CheckedContinuation<String?, Error>?
    var isWaiting: Bool { pending != nil }

    func wait() async throws -> String? {
        try await withCheckedThrowingContinuation { pending = $0 }
    }

    func answer(_ value: String?) {
        let continuation = pending
        pending = nil
        continuation?.resume(returning: value)
    }
}
