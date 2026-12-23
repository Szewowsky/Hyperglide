import AVFoundation
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Time that moves only when a test says so.
@MainActor
final class ConversationClock {
    private final class Reading: @unchecked Sendable {
        private let lock = NSLock()
        private var _now: TimeInterval = 1_000
        var now: TimeInterval { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
    }

    private let reading = Reading()
    private var sleepers: [(due: TimeInterval, wake: CheckedContinuation<Void, Never>)] = []
    /// Stand-in models now working.
    private(set) var workingModels = 0

    var now: TimeInterval { reading.now }
    var read: @Sendable () -> TimeInterval { { [reading] in reading.now } }
    var nextWake: TimeInterval? { sleepers.map(\.due).min() }

    func sleep(_ seconds: TimeInterval) async {
        await withCheckedContinuation { sleepers.append((reading.now + seconds, $0)) }
    }

    func work(_ seconds: TimeInterval) async {
        workingModels += 1
        await sleep(seconds)
        workingModels -= 1
    }

    /// Moves to `time` and wakes whoever waited for it.
    func move(to time: TimeInterval) {
        reading.now = max(reading.now, time)
        let due = sleepers.filter { $0.due <= reading.now + 1e-9 }
        sleepers.removeAll { $0.due <= reading.now + 1e-9 }
        for sleeper in due { sleeper.wake.resume() }
    }

    func finish() {
        for sleeper in sleepers { sleeper.wake.resume() }
        sleepers = []
    }
}

/// One word, or a pause, of synthetic speech.
enum Spoken {
    case word(String)
    case pause(Double)
}

/// A real `SpeechListener` in a ⌘D conversation: a microphone fed from buffers, Apple's recognizer played with its
/// lag, and a stand-in for the local model that hears only what is in the audio it was given. Times are virtual.
///
/// The Apple stand-in is a recipient of the voice (R6): the rig answers for it explicitly, in its own preferences,
/// unless a test asks for a profile that never answered (`appleSpeech: .undecided`).
@MainActor
final class ConversationRig {
    struct Sent { let text: String; let at: TimeInterval }
    struct Word { let text: String; let start: TimeInterval; let end: TimeInterval }

    static let wordSeconds = 0.3
    let clock = ConversationClock()
    let settings: AppSettings
    let store: VoiceModelStore
    private(set) var speech: SpeechListener!
    private(set) var sent: [Sent] = []
    private(set) var errors: [String] = []
    /// Every live text the listener showed, in order ("" when it cleared them).
    private(set) var partials: [String] = []
    /// What starts asked for: the two system prompts and Apple engines.
    private(set) var speechPermissionRequests = 0
    private(set) var microphonePermissionRequests = 0
    private(set) var recognizersMade = 0
    /// While true, every Apple engine's setup waits for `resumeSetup(at:)`, as for a model being downloaded.
    var holdsRecognizerSetup = false
    /// Everything said so far, and when.
    private(set) var words: [Word] = []
    /// End of the last sound, on the clock.
    private(set) var speechEnd: TimeInterval = 0
    /// How far Apple's words trail the audio.
    var appleLag = 0.5
    /// What the microphone hears between words.
    var noise: Float = 0.001

    private let suite: String
    private let folder: URL
    private let perf: PerfTrace
    private let opened = ConversationMicrophone.Box()
    /// The newest Apple engine; one is made for every session, as the app does.
    private var recognizer = LaggingRecognizer()
    private var engines: [LaggingRecognizer] = []
    private var setups: [CheckedContinuation<Void, Never>] = []
    private let model = Model()
    private var audioTime: TimeInterval
    private var pendingSamples: [Float] = []
    private var onSent: (String) -> Void = { _ in }

    /// What the stand-in model was asked, off the main thread.
    final class Model: @unchecked Sendable {
        private let lock = NSLock()
        private var _vocabulary: [String] = []
        private var _heard: [String] = []
        private var _reply: (@Sendable ([Float]) async -> ModelTranscriptOutcome)?
        private var _latency = 0.09
        var vocabulary: [String] { get { lock.withLock { _vocabulary } } set { lock.withLock { _vocabulary = newValue } } }
        /// The words in each stretch of audio it was given.
        var heard: [String] { get { lock.withLock { _heard } } set { lock.withLock { _heard = newValue } } }
        var reply: (@Sendable ([Float]) async -> ModelTranscriptOutcome)? {
            get { lock.withLock { _reply } } set { lock.withLock { _reply = newValue } }
        }
        var latency: TimeInterval { get { lock.withLock { _latency } } set { lock.withLock { _latency = newValue } } }
    }

    init(mode: VoiceCommitMode? = nil, pause: Double = 1.5, modelReady: Bool = true,
         appleSpeech: AppleSpeechConsent = .granted) throws {
        suite = "app.glide.tests.conversation-\(UUID())"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!)
        if appleSpeech != .undecided { settings.setAppleSpeechConsent(appleSpeech) }
        settings.voiceLocale = "pl-PL"
        settings.voiceAccuracy = .parakeetV3
        settings.voiceCommitPause = pause
        if let mode { settings.voiceCommitMode = mode }
        perf = PerfTrace(file: folder.appendingPathComponent("perf.jsonl"), isEnabled: { true })
        audioTime = clock.now
        let model = self.model, clock = self.clock, opened = self.opened
        let decoder: VoiceModelStore.Decoder = { samples, _ in
            let text = Self.words(in: samples, vocabulary: model.vocabulary)
            model.heard.append(text)
            if let reply = model.reply { return await reply(samples) }
            await clock.work(model.latency)
            return .text(text)
        }
        store = VoiceModelStore(selection: .parakeetV3, root: folder, decoder: modelReady ? decoder : nil,
                                observeMemoryPressure: false)
        var environment = SpeechEnvironment(
            requestSpeechRecognition: { [weak self] in
                self?.speechPermissionRequests += 1
                return .authorized
            },
            requestMicrophone: { [weak self] in
                self?.microphonePermissionRequests += 1
                return .authorized
            },
            microphoneAllowed: { true },
            openMicrophone: { _, sink, _ in opened.open(sink) },
            makeRecognizer: { [weak self] _ in
                guard let self else { throw CancellationError() }
                return await self.makeEngine()
            },
            makeRecorder: { UtteranceRecorder() },
            perf: perf)
        environment.now = clock.read
        environment.sleep = { seconds in await clock.sleep(seconds) }
        speech = SpeechListener(settings: settings, voiceModel: store, environment: environment)
        recognizer.now = clock.read
        speech.onError = { [weak self] in self?.errors.append($0) }
        speech.onPartial = { [weak self] in self?.partials.append($0) }
        speech.onUtterance = { [weak self] text in
            guard let self else { return }
            self.sent.append(Sent(text: text, at: self.clock.now))
            self.onSent(text)
            self.perf.submitted(voice: true, characters: text.count)
            self.perf.finish(self.perf.takeSubmitted(.local), .done)
        }
    }

    /// What each stretch of audio sent to the model held, in order.
    var decoded: [String] { model.heard }
    var texts: [String] { sent.map(\.text) }
    var modelLatency: TimeInterval { get { model.latency } set { model.latency = newValue } }
    var modelReply: (@Sendable ([Float]) async -> ModelTranscriptOutcome)? { get { model.reply } set { model.reply = newValue } }

    // MARK: Apple engines

    var pendingSetups: Int { setups.count }

    /// Waits, at most `timeout` of real time, until `count` setups wait. Otherwise lets every setup go on and
    /// throws, so no start is left hanging.
    func waitForSetups(_ count: Int, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while setups.count < count {
            guard ContinuousClock.now < deadline else {
                let waiting = setups.count
                releaseSetups()
                throw ConversationRigError.setupsNotReached(expected: count, waiting: waiting)
            }
            await Task.yield()
        }
    }

    /// Lets the setup at `index` (oldest first) go on. Without one there, lets every setup go on and throws.
    func resumeSetup(at index: Int) throws {
        guard setups.indices.contains(index) else {
            let waiting = setups.count
            releaseSetups()
            throw ConversationRigError.noSetup(index: index, waiting: waiting)
        }
        setups.remove(at: index).resume()
    }

    /// Every setup goes on, and later ones no longer wait.
    func releaseSetups() {
        holdsRecognizerSetup = false
        let waiting = setups
        setups = []
        for setup in waiting { setup.resume() }
    }

    var microphonesOpened: Int { opened.count }
    /// The callbacks the current Apple engine holds. Kept by a test, they are what that engine calls later, whatever
    /// is connected afterwards.
    var appleCallbacks: (onText: ((String) -> Void)?, onFailure: ((String) -> Void)?) {
        (recognizer.onText, recognizer.onFailure)
    }
    /// How many times Apple engines were ended, and whether the current one was.
    var appleEngineEnds: Int { engines.reduce(0) { $0 + $1.ends } }
    var currentEngineEnded: Bool { recognizer.ends > 0 }

    /// A new engine that nothing heard before carries over to. It is the current one at once.
    private func makeEngine() async -> LiveSpeechEngine {
        recognizersMade += 1
        let engine = LaggingRecognizer()
        engine.now = clock.read
        engines.append(engine)
        recognizer = engine
        if holdsRecognizerSetup { await withCheckedContinuation { setups.append($0) } }
        return engine
    }

    func start(_ mode: SpeechListeningMode = .continuous) async throws {
        try await speech.start(mode: mode)
        XCTAssertTrue(speech.isListening)
        audioTime = clock.now
        try await listen(0.3) // The room, before anyone speaks.
    }

    func cleanUp() async {
        releaseSetups()
        speech.stop()
        clock.finish()
        await drain()
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Speaking

    /// Says the words one after another, 50 ms apart.
    func say(_ text: String) async throws {
        for word in text.split(separator: " ") { try await speak([.word(String(word)), .pause(0.05)]) }
    }

    func speak(_ script: [Spoken]) async throws {
        for part in script {
            switch part {
            case .pause(let seconds): try await listen(seconds)
            case .word(let text):
                let index = model.vocabulary.count
                model.vocabulary.append(text)
                let start = audioTime + Double(pendingSamples.count) / 16_000
                let word = Word(text: text, start: start, end: start + Self.wordSeconds)
                words.append(word)
                speechEnd = word.end
                recognizer.later((text, word.end, word.end + appleLag))
                try await hear(Self.tone(index, seconds: Self.wordSeconds))
            }
        }
    }

    /// Nobody speaks for `seconds`.
    func listen(_ seconds: Double) async throws {
        let level = noise
        try await hear((0..<Int((seconds * 16_000).rounded())).map { $0 % 2 == 0 ? level : -level })
    }

    /// 100 ms buffers, each delivered when its last sample has been recorded; whatever was due meanwhile happens first.
    func hear(_ samples: [Float], rate: Double = 16_000) async throws {
        pendingSamples += samples
        let size = Int(rate / 10)
        while pendingSamples.count >= size {
            let buffer = Array(pendingSamples.prefix(size))
            pendingSamples.removeFirst(size)
            audioTime += 0.1
            try await advance(to: audioTime)
            try XCTUnwrap(opened.microphone).feed(buffer, rate: rate)
            await settle()
        }
    }

    /// A recording, with Apple's words for it: each at the moment it is heard, as a share of the voiced time.
    func play(_ samples: [Float], rate: Double, live: [(text: String, end: Double)],
              onSent: @escaping (String) -> Void = { _ in }) async throws {
        self.onSent = onSent
        let began = audioTime
        for word in live { recognizer.later((word.text, began + word.end, began + word.end + appleLag)) }
        speechEnd = began + (live.last?.end ?? 0)
        try await hear(samples, rate: rate)
        pendingSamples = []
    }

    /// Time passes with the microphone off.
    func clockRuns(_ seconds: Double) async throws {
        await settle()
        try await advance(to: clock.now + seconds)
    }

    private func advance(to time: TimeInterval) async throws {
        while let next = [clock.nextWake, recognizer.nextDue].compactMap({ $0 }).min(), next <= time {
            clock.move(to: next)
            await settle()
            recognizer.deliverDue()
            await settle()
        }
        clock.move(to: time)
        await settle()
    }

    /// Everything the last event led to has happened; a model that is working waits for the clock.
    private func settle() async {
        await drain()
        let deadline = ContinuousClock.now + .seconds(20)
        while speech.isWaitingForModel, clock.workingModels == 0 {
            guard ContinuousClock.now < deadline else { return XCTFail("the model never answered") }
            try? await Task.sleep(for: .microseconds(200))
            await drain()
        }
    }

    private func drain() async {
        for _ in 0..<6 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }

    func perfRows() throws -> [[String: Any]] {
        perf.flush()
        guard let text = try? String(contentsOf: folder.appendingPathComponent("perf.jsonl"), encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    // MARK: Audio that carries its words

    /// Word number `index`, as a pitch of its own.
    nonisolated private static func tone(_ index: Int, seconds: Double) -> [Float] {
        let pitch = Double(300 + 120 * index)
        return (0..<Int(seconds * 16_000)).map { Float(0.3 * sin(2 * .pi * pitch * Double($0) / 16_000)) }
    }

    /// Reads the words back from the pitch of every 50 ms.
    nonisolated private static func words(in samples: [Float], vocabulary: [String]) -> String {
        var found: [Int] = []
        for start in stride(from: 0, to: samples.count - 799, by: 400) {
            let window = samples[start..<start + 800]
            guard window.allSatisfy({ abs($0) < 0.5 }), window.reduce(0, { $0 + $1 * $1 }) / 800 > 0.04 else { continue }
            let crossings = zip(window, window.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
            let index = Int(((Double(crossings) / 0.1 - 300) / 120).rounded())
            if vocabulary.indices.contains(index), found.last != index { found.append(index) }
        }
        return found.map { vocabulary[$0] }.joined(separator: " ")
    }
}

/// A held Apple setup the test expected was not there; every setup was let go before this was thrown.
enum ConversationRigError: Error {
    case setupsNotReached(expected: Int, waiting: Int)
    case noSetup(index: Int, waiting: Int)
}

/// Apple's recognizer: the words since the current task began, each `appleLag` late. A replaced task never delivers.
@MainActor
private final class LaggingRecognizer: LiveSpeechEngine {
    var onText: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    var now: () -> TimeInterval = { 0 }
    private(set) var ends = 0
    private var coming: [(text: String, spoken: TimeInterval, due: TimeInterval)] = []
    private var text: [String] = []

    var nextDue: TimeInterval? { coming.map(\.due).min() }
    func later(_ word: (text: String, spoken: TimeInterval, due: TimeInterval)) { coming.append(word) }

    func deliverDue() {
        let due = coming.filter { $0.due <= now() + 1e-9 }.sorted { $0.due < $1.due }
        guard !due.isEmpty else { return }
        coming.removeAll { $0.due <= now() + 1e-9 }
        text += due.map(\.text)
        onText?(text.joined(separator: " "))
    }

    func attach(_ sink: SpeechAudioSink) {}
    func startNextUtterance() {
        text = []
        coming.removeAll { $0.spoken <= now() }
    }
    func end() { ends += 1 }
}
