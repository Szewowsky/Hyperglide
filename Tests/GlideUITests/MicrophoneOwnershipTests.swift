import AVFoundation
import Combine
import GlideCore
import GlideTestSupport
import Speech
import XCTest
@testable import Glide

/// Integration tests for ticket 10 (single microphone owner, live presence checks, zero-drop PTT handoff,
/// ReplySpeaker/UpdateQuiet/Astra compatibility, and ActiveMicrophoneIndicator with hidden orb).
/// Uses a fake microphone, fake presence probe, fake speech synthesizer, and controlled fake clock/sleeper:
/// never touches hardware microphones, speakers, or real wall-clock waits.
@MainActor
final class MicrophoneOwnershipTests: XCTestCase {

    // MARK: - Test doubles

    private final class MockOpenMicrophone: OpenMicrophone, @unchecked Sendable {
        let uid: String
        let notificationSource: AnyObject = NSObject()
        private let lock = NSLock()
        private var _sink: SpeechAudioSink
        private var _isRunning = true
        private var _isClosed = false
        private var _replaceCount = 0
        private let onClose: @Sendable () -> Void

        init(uid: String, sink: SpeechAudioSink, onClose: @escaping @Sendable () -> Void) {
            self.uid = uid
            self._sink = sink
            self.onClose = onClose
        }

        var isRunning: Bool { lock.withLock { _isRunning && !_isClosed } }
        var isClosed: Bool { lock.withLock { _isClosed } }
        var replaceCount: Int { lock.withLock { _replaceCount } }

        func stopRunningUnexpectedly() {
            lock.withLock { _isRunning = false }
        }

        func close() {
            let shouldNotify = lock.withLock { () -> Bool in
                guard !_isClosed else { return false }
                _isClosed = true
                _isRunning = false
                return true
            }
            if shouldNotify { onClose() }
        }

        func replaceSink(_ sink: SpeechAudioSink) -> Bool {
            let previous = lock.withLock { () -> SpeechAudioSink? in
                guard _isRunning && !_isClosed else { return nil }
                _replaceCount += 1
                defer { _sink = sink }
                return _sink
            }
            guard let previous else { return false }
            previous.close()
            return true
        }

        func feed(_ samples: [Float], rate: Double = 16_000) {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { return }
            // Deliver in realistic ~100 ms tap buffers so AVAudioConverter never truncates a large slice.
            let chunkFrames = max(1, Int(rate * 0.1))
            var offset = 0
            while offset < samples.count {
                let length = min(chunkFrames, samples.count - offset)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)),
                      let channel = buffer.floatChannelData?[0] else { return }
                buffer.frameLength = AVAudioFrameCount(length)
                samples.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        channel.update(from: base.advanced(by: offset), count: length)
                    }
                }
                let currentSink = lock.withLock { _isClosed ? nil : _sink }
                currentSink?.consume(buffer)
                offset += length
            }
        }
    }

    private final class MockHardwarePool: @unchecked Sendable {
        private let lock = NSLock()
        private var _openCount = 0
        private var _closeCount = 0
        private var _maxConcurrentOpen = 0
        private var _microphones: [MockOpenMicrophone] = []
        private var _failNextOpenWith: Error?
        private var _deferredWork: [@Sendable () -> Void] = []
        private var _deferHardware = false

        var openCount: Int { lock.withLock { _openCount } }
        var closeCount: Int { lock.withLock { _closeCount } }
        var currentlyOpen: Int { lock.withLock { _openCount - _closeCount } }
        var maxConcurrentOpen: Int { lock.withLock { _maxConcurrentOpen } }
        var microphones: [MockOpenMicrophone] { lock.withLock { _microphones } }

        func setDeferHardware(_ deferWork: Bool) {
            lock.withLock { _deferHardware = deferWork }
        }

        func setFailNextOpen(_ error: Error?) {
            lock.withLock { _failNextOpenWith = error }
        }

        func schedule(_ work: @escaping @Sendable () -> Void) {
            let shouldDefer = lock.withLock { () -> Bool in
                if _deferHardware {
                    _deferredWork.append(work)
                    return true
                }
                return false
            }
            if !shouldDefer { work() }
        }

        func drainDeferred() {
            while true {
                let next = lock.withLock { () -> (@Sendable () -> Void)? in
                    guard !_deferredWork.isEmpty else { return nil }
                    return _deferredWork.removeFirst()
                }
                guard let next else { break }
                next()
            }
        }

        func open(uid: String, sink: SpeechAudioSink, stillWanted: @Sendable () -> Bool) throws -> any OpenMicrophone {
            if let error = lock.withLock({ () -> Error? in
                defer { _failNextOpenWith = nil }
                return _failNextOpenWith
            }) {
                throw error
            }
            guard stillWanted() else { throw CancellationError() }
            let mic = MockOpenMicrophone(uid: uid, sink: sink) { [weak self] in
                self?.lock.withLock { self?._closeCount += 1 }
            }
            lock.withLock {
                _openCount += 1
                _maxConcurrentOpen = max(_maxConcurrentOpen, _openCount - _closeCount)
                _microphones.append(mic)
            }
            return mic
        }
    }

    @MainActor
    private final class MockSynthesizer: SpeechSynthesizing {
        var isSpeaking = false
        var isPaused = false
        var onDidFinish: ((ObjectIdentifier) -> Void)?
        var onDidCancel: ((ObjectIdentifier) -> Void)?
        private(set) var spokenUtterances: [AVSpeechUtterance] = []
        private(set) var stopCalls = 0

        func speak(_ utterance: AVSpeechUtterance) {
            isSpeaking = true
            spokenUtterances.append(utterance)
        }

        @discardableResult
        func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
            stopCalls += 1
            let was = isSpeaking || isPaused
            isSpeaking = false
            isPaused = false
            return was
        }

        func simulateDidFinish(_ utterance: AVSpeechUtterance) {
            isSpeaking = false
            onDidFinish?(ObjectIdentifier(utterance))
        }

        func simulateDidCancel(_ utterance: AVSpeechUtterance) {
            isSpeaking = false
            onDidCancel?(ObjectIdentifier(utterance))
        }
    }

    @MainActor
    private final class ControlledSleeper {
        private var waiters: [(seconds: TimeInterval, continuation: CheckedContinuation<Void, Never>)] = []

        var pendingCount: Int { waiters.count }
        var lastRequestedDuration: TimeInterval? { waiters.last?.seconds }

        func sleep(_ seconds: TimeInterval) async {
            await withCheckedContinuation { cont in
                waiters.append((seconds, cont))
            }
        }

        func fireAll() {
            let current = waiters
            waiters = []
            for item in current { item.continuation.resume() }
        }
    }

    /// Work that hops between threads needs more than one `Task.yield()` on a busy Mac: waits for what it leads to, at most 10 s.
    private func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
    }

    private final class SignalBox: @unchecked Sendable {
        private let lock = NSLock()
        private var signaled = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func signal() {
            let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                signaled = true
                defer { waiters = [] }
                return waiters
            }
            for waiter in toResume { waiter.resume() }
        }

        func wait() async {
            await withCheckedContinuation { cont in
                let ready = lock.withLock { () -> Bool in
                    if signaled { return true }
                    waiters.append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }
    }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ModelTranscriptOutcome, Never>?

        func wait() async -> ModelTranscriptOutcome {
            await withCheckedContinuation { cont in
                lock.withLock { continuation = cont }
            }
        }

        func resume(with outcome: ModelTranscriptOutcome) {
            let cont = lock.withLock { () -> CheckedContinuation<ModelTranscriptOutcome, Never>? in
                defer { continuation = nil }
                return continuation
            }
            cont?.resume(returning: outcome)
        }
    }

    private final class PresenceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _presence = LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false)
        var presence: LiveSystemPresence {
            get { lock.withLock { _presence } }
            set { lock.withLock { _presence = newValue } }
        }
    }

    private static func speechSamples(seconds: Double, frequency: Double = 440, amplitude: Float = 0.25) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { i in amplitude * sin(Float(2 * Double.pi * frequency * Double(i) / 16_000)) }
    }

    private static func silenceSamples(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    private func makeSettings(language: InterfaceLanguage = .polish) -> (AppSettings, UserDefaults, String) {
        let suite = "app.glide.tests.mic-owner-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults, preferredLanguages: [language == .polish ? "pl-PL" : "en-US"])
        settings.interfaceLanguage = language
        settings.voiceLocale = language == .polish ? "pl-PL" : "en-US"
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        return (settings, defaults, suite)
    }

    private func makeReadyModelStore(
        decoder: VoiceModelStore.Decoder? = nil,
        parakeetDecoder: VoiceModelStore.Decoder? = nil
    ) -> VoiceModelStore {
        let defaultDecoder: VoiceModelStore.Decoder = { _, _ in .text("otwórz notatki") }
        return VoiceModelStore(
            selection: .parakeetV3,
            decoder: decoder ?? defaultDecoder,
            parakeetDecoder: parakeetDecoder ?? decoder ?? defaultDecoder,
            isDownloaded: { _, _ in true },
            perf: PerfTrace(isEnabled: { false }),
            observeMemoryPressure: false
        )
    }

    // MARK: - K1: Fake microphone — overlapping blocks, late completions, disconnects, single owner

    func testK1OverlappingBlocksLateCompletionsAndExclusivePreemptionKeepSingleOwner() async {
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let sleeper = ControlledSleeper()
        var hasDevice = true
        var micAllowed = true
        let store = makeReadyModelStore()

        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { micAllowed },
            hasInputDevice: { _ in hasDevice },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { await sleeper.sleep($0) },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )

        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", deviceUID: "mic-1", environment: env)

        // 1. Enable while hardware open is deferred -> owner claims DURING opening -> late open must close immediately.
        pool.setDeferHardware(true)
        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(pool.currentlyOpen, 0)
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)

        let convLease = coordinator.claimExclusive(.conversation, deviceUID: "mic-1")
        XCTAssertEqual(coordinator.currentOwner, .conversation)
        pool.drainDeferred()
        XCTAssertEqual(pool.currentlyOpen, 0, "revoked standby open must never stay open")
        XCTAssertEqual(pool.openCount, 0, "cancellation token stops hardware before opening")
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)

        // 2. Release conversation (twice + stale lease) -> standby opens cleanly.
        pool.setDeferHardware(false)
        coordinator.releaseExclusive(convLease)
        coordinator.releaseExclusive(convLease) // duplicate release is a no-op
        coordinator.releaseExclusive(MicrophoneLease(id: 999, owner: .pushToTalk, deviceUID: "mic-1"))
        XCTAssertEqual(pool.currentlyOpen, 1)
        XCTAssertEqual(pool.maxConcurrentOpen, 1)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)
        XCTAssertEqual(coordinator.currentOwner, .standby)

        // 3. Overlapping locks + sleep + reply speaking + trial voice -> mic closes immediately and stays closed until ALL clear.
        coordinator.handlePresenceReason(.systemAsleep, active: true)
        coordinator.handlePresenceReason(.screenLocked, active: true)
        coordinator.handleReplySpeakingChanged(true)
        let trialLease = coordinator.claimExclusive(.trialVoice, deviceUID: "mic-1")
        XCTAssertEqual(pool.currentlyOpen, 0)
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)

        coordinator.handlePresenceReason(.systemAsleep, active: false)
        XCTAssertEqual(pool.currentlyOpen, 0, "still locked, speaking, and trial active")
        coordinator.releaseExclusive(trialLease)
        XCTAssertEqual(pool.currentlyOpen, 0, "still locked and speaking")
        coordinator.handlePresenceReason(.screenLocked, active: false)
        XCTAssertEqual(pool.currentlyOpen, 0, "still speaking")
        coordinator.handleReplySpeakingChanged(false)
        XCTAssertEqual(pool.currentlyOpen, 0, "must wait 0.5 s cooldown after speech ends")
        await until { sleeper.lastRequestedDuration == 0.5 }
        XCTAssertEqual(sleeper.lastRequestedDuration, 0.5)
        sleeper.fireAll()
        await until { pool.currentlyOpen == 1 }
        XCTAssertEqual(pool.currentlyOpen, 1, "reopens once all overlapping reasons and 0.5 s cooldown clear")
        XCTAssertEqual(pool.maxConcurrentOpen, 1)

        // 4. Disconnected device closes standby and keeps it paused until device reconnects.
        hasDevice = false
        let runningMic = try! XCTUnwrap(pool.microphones.last)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: runningMic.notificationSource)
        XCTAssertEqual(pool.currentlyOpen, 0)
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.noInputDevice))
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)

        hasDevice = true
        coordinator.refreshDeviceAvailability()
        XCTAssertEqual(pool.currentlyOpen, 1)
        XCTAssertEqual(pool.maxConcurrentOpen, 1)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)

        // 5. Permission loss prevents opening; disabling closes immediately.
        micAllowed = false
        coordinator.refreshMicrophonePermission()
        XCTAssertEqual(pool.currentlyOpen, 0)
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.microphonePermissionMissing))
        coordinator.setStandbyEnabled(false)
        micAllowed = true
        coordinator.refreshMicrophonePermission()
        XCTAssertEqual(pool.currentlyOpen, 0, "never opens after user turned standby off")
    }

    func testK1PauseInvalidatesInFlightDecodeAndRequiresFreshWakePhrase() async {
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let decodeStarted = SignalBox()
        let decodeGate = OutcomeBox()

        let store = makeReadyModelStore(parakeetDecoder: { _, _ in
            decodeStarted.signal()
            return await decodeGate.wait()
        })
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )

        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        var events: [StandbyEvent] = []
        coordinator.onStandbyEvent = { events.append($0) }
        coordinator.setStandbyEnabled(true)

        // Feed brief room silence to calibrate floor, then enough speech to start prefix decode.
        let mic1 = try! XCTUnwrap(pool.microphones.last)
        mic1.feed(Self.silenceSamples(seconds: 0.2))
        mic1.feed(Self.speechSamples(seconds: 1.6))
        await decodeStarted.wait()

        // Lock screen -> interrupts standby and closes mic.
        coordinator.handlePresenceReason(.screenLocked, active: true)
        XCTAssertEqual(pool.currentlyOpen, 0)
        XCTAssertFalse(coordinator.standbySession.recorder.containsNonZeroSamples, "samples zeroed on pause")

        // Late decode from before lock arrives -> must be discarded!
        decodeGate.resume(with: .text("Hej Hyperglide"))
        await coordinator.standbySession.waitForActiveDecode()
        XCTAssertFalse(events.contains(.wakeOnlyDetected), "stale decode before pause must be invalidated")
        XCTAssertFalse(events.contains(where: { if case .command = $0 { return true }; return false }))

        // Unlock -> fresh wake phrase is required (plain command without wake phrase does nothing).
        coordinator.handlePresenceReason(.screenLocked, active: false)
        XCTAssertEqual(pool.currentlyOpen, 1)
        XCTAssertEqual(coordinator.standbyPhase, .watching, "must be back in watching, not listeningCommand")
    }

    // MARK: - K2: Woken-but-locked Mac, start on locked Mac, and unknown CGSession state

    func testK2LiveSystemPresenceFailsClosedOnLockedOffConsoleAsleepOrNil() {
        // Nil session dictionary -> unknown -> paused.
        let nilDict = LiveSystemPresence.from(sessionDictionary: nil, displaysAsleep: false)
        XCTAssertTrue(nilDict.blockers.contains(.sessionStateUnknown))

        // Missing console key -> fail closed.
        let missingConsole = LiveSystemPresence.from(sessionDictionary: ["CGSSessionScreenIsLocked": false], displaysAsleep: false)
        XCTAssertTrue(missingConsole.blockers.contains(.sessionStateUnknown))

        // Screen locked -> .screenLocked.
        let locked = LiveSystemPresence.from(
            sessionDictionary: ["CGSSessionScreenIsLocked": true, "kCGSSessionOnConsoleKey": true],
            displaysAsleep: false
        )
        XCTAssertEqual(locked.blockers, [.screenLocked])

        // Another user active -> .sessionInactive.
        let otherUser = LiveSystemPresence.from(
            sessionDictionary: ["CGSSessionScreenIsLocked": false, "kCGSSessionOnConsoleKey": false],
            displaysAsleep: false
        )
        XCTAssertEqual(otherUser.blockers, [.sessionInactive])

        // Display asleep -> .displayAsleep; unreadable displays -> .sessionStateUnknown.
        let asleep = LiveSystemPresence.from(
            sessionDictionary: ["CGSSessionScreenIsLocked": false, "kCGSSessionOnConsoleKey": true],
            displaysAsleep: true
        )
        XCTAssertEqual(asleep.blockers, [.displayAsleep])

        let unknownDisplay = LiveSystemPresence.from(
            sessionDictionary: ["CGSSessionScreenIsLocked": false, "kCGSSessionOnConsoleKey": true],
            displaysAsleep: nil
        )
        XCTAssertEqual(unknownDisplay.blockers, [.sessionStateUnknown])

        // All clear -> empty set.
        let clear = LiveSystemPresence.from(
            sessionDictionary: ["CGSSessionScreenIsLocked": false, "kCGSSessionOnConsoleKey": true],
            displaysAsleep: false
        )
        XCTAssertTrue(clear.blockers.isEmpty)
    }

    func testK2StartOnLockedMacAndWakeWhileLockedNeverOpenMicrophone() async {
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        presence.presence = LiveSystemPresence(screenLocked: true, sessionOnConsole: true, displaysAsleep: false)
        let store = makeReadyModelStore()
        let workspaceCenter = NotificationCenter()
        let lockEvent = Notification.Name("app.hyperglide.tests.k2.lock.\(UUID().uuidString)")
        let unlockEvent = Notification.Name("app.hyperglide.tests.k2.unlock.\(UUID().uuidString)")

        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        var awayCount = 0
        let observer = AwayObserver(
            workspaceCenter: workspaceCenter,
            lockEvent: lockEvent,
            unlockEvent: unlockEvent,
            readPresence: { presence.presence },
            onReasonChange: { reason, active in coordinator.handlePresenceReason(reason, active: active) },
            onAway: { awayCount += 1 }
        )
        defer { observer.stop() }
        XCTAssertEqual(AwayObserver.screenUnlocked.rawValue, "com.apple.screenIsUnlocked")

        // 1. Start on already locked Mac -> never opens hardware!
        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(pool.openCount, 0, "start on locked Mac must never open microphone")
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.screenLocked))

        // 2. Sleep and wake while STILL locked -> still never opens!
        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(awayCount, 1)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(awayCount, 1, "wake is not away")
        XCTAssertEqual(pool.openCount, 0, "woken-but-locked Mac must never open microphone")

        // 3. Unlock event fires while live presence is nil (unknown) -> STILL never opens!
        presence.presence = LiveSystemPresence(screenLocked: nil, sessionOnConsole: nil, displaysAsleep: false)
        DistributedNotificationCenter.default().postNotificationName(unlockEvent, object: nil, userInfo: nil, deliverImmediately: true)
        for _ in 0..<50 where coordinator.standbyPauseReasons.contains(.screenLocked) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pool.openCount, 0, "unknown session state must keep microphone closed")
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.sessionStateUnknown))

        // 4. Now unlocked + console active + display awake -> return event opens microphone!
        presence.presence = LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false)
        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(pool.openCount, 1)
        XCTAssertEqual(pool.currentlyOpen, 1)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)
    }

    // MARK: - K3: Held shortcut handoff without losing first word or leaking standby audio

    func testK3PushToTalkHandsOffSameDeviceWithoutReopenAndWithoutPreKeypressStandbyAudio() async throws {
        let (settings, defaults, suite) = makeSettings(language: .polish)
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.voiceInputDeviceUID = "mic-shared"

        let pool = MockHardwarePool()
        let presence = PresenceBox()
        final class SamplesBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [[Float]] = []
            func append(_ s: [Float]) { lock.withLock { items.append(s) } }
            var first: [Float]? { lock.withLock { items.first } }
        }
        let decodedSamples = SamplesBox()
        let store = makeReadyModelStore(decoder: { samples, _ in
            decodedSamples.append(samples)
            return .text("otwórz Notatki")
        })

        let coordEnv = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(
            voiceModel: store,
            localeIdentifier: "pl-PL",
            deviceUID: "mic-shared",
            environment: coordEnv
        )

        var speechEnv = SpeechEnvironment(
            requestSpeechRecognition: { .authorized },
            requestMicrophone: { .authorized },
            microphoneAllowed: { true },
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            takeRunningMicrophone: { uid, sink in coordinator.takeHandedOffMicrophone(uid: uid, sink: sink) },
            makeRecognizer: { _ in XCTFail("local-only PTT must not create Apple recognizer"); throw CancellationError() },
            makeRecorder: { UtteranceRecorder() },
            perf: PerfTrace(isEnabled: { false })
        )
        speechEnv.now = { 0 }
        let speech = SpeechListener(settings: settings, voiceModel: store, environment: speechEnv)
        var heard: [String] = []
        speech.onUtterance = { heard.append($0) }

        // 1. Standby opens mic-shared and hears background speech BEFORE key press (900 Hz tone).
        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(pool.openCount, 1)
        XCTAssertEqual(pool.closeCount, 0)
        let sharedMic = try XCTUnwrap(pool.microphones.first)
        sharedMic.feed(Self.speechSamples(seconds: 0.4, frequency: 900))

        // 2. PTT key down on SAME device -> direct handoff: ZERO close, ZERO reopen!
        let pttLease = coordinator.claimExclusive(.pushToTalk, deviceUID: "mic-shared", allowHandoff: true)
        speech.preRoll(for: .scheduleHoldTimer(sessionID: 1), allowed: true)
        coordinator.discardUnusedHandoff()

        XCTAssertEqual(pool.openCount, 1, "must reuse already-open microphone on same device")
        XCTAssertEqual(pool.closeCount, 0, "must NOT close and reopen on same device")
        XCTAssertEqual(sharedMic.replaceCount, 1, "sink swapped directly on running microphone")
        XCTAssertFalse(coordinator.standbySession.recorder.containsNonZeroSamples, "standby samples wiped on handoff")

        // 3. First syllable spoken immediately after key-down (before hold threshold) + rest after start.
        let firstWord = Self.speechSamples(seconds: 0.25, frequency: 300)
        let restOfSentence = Self.speechSamples(seconds: 0.45, frequency: 300)
        sharedMic.feed(firstWord)

        try await speech.start(mode: .pushToTalk)
        XCTAssertTrue(speech.isListening)
        XCTAssertEqual(pool.openCount, 1, "still the single handed-off microphone")

        sharedMic.feed(restOfSentence)
        _ = speech.stopAndCommit()
        coordinator.releaseExclusive(pttLease)
        HeldMicrophone.queue.sync {}

        for _ in 0..<100 where heard.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(heard, ["otwórz Notatki"])
        let captured = try XCTUnwrap(decodedSamples.first)
        // Dictation received ONLY the 0.70 s spoken after key-down, NOT the 0.40 s standby audio before it!
        let capturedSeconds = Double(captured.count) / 16_000.0
        XCTAssertGreaterThanOrEqual(capturedSeconds, 0.65, "first word after key-down preserved")
        XCTAssertLessThan(capturedSeconds, 0.85, "pre-keypress standby audio must NOT leak into dictation")
    }

    func testK3InFlightStandbyDecodeLosesImmediatelyToDictationUnder100ms() async {
        let standbyDecodeStarted = SignalBox()
        let fastStore = VoiceModelStore(
            selection: .best,
            decoder: { _, _ in .text("szybkie dyktowanie") },
            parakeetDecoder: { _, _ in
                standbyDecodeStarted.signal()
                try? await Task.sleep(for: .seconds(5))
                return .text("Hej Hyperglide spóźnione")
            },
            isDownloaded: { _, _ in true },
            perf: PerfTrace(isEnabled: { false }),
            observeMemoryPressure: false
        )

        let standbyTask = Task {
            await fastStore.transcribeForStandby(Self.speechSamples(seconds: 0.6), localeIdentifier: "pl-PL")
        }
        await standbyDecodeStarted.wait()

        // PTT starts -> dictation priority cancels standby decode immediately and runs dictation < 100 ms.
        let started = ContinuousClock.now
        fastStore.beginDictationPriority()
        let dictationOutcome = await fastStore.transcribe(Self.speechSamples(seconds: 0.4), language: "pl")
        let elapsed = started.duration(to: .now)
        fastStore.endDictationPriority()

        XCTAssertEqual(dictationOutcome, .text("szybkie dyktowanie"))
        XCTAssertLessThan(elapsed, .milliseconds(100), "dictation must not wait > 100 ms for standby decode")

        let standbyOutcome = await standbyTask.value
        XCTAssertEqual(standbyOutcome, .failed("preempted"), "in-flight standby decode result must be discarded")
    }

    // MARK: - K4: ReplySpeaker, UpdateQuiet, Astra clips work while watching; updates pause during command

    func testK4ReplySpeakerReportsEndAndStopAndHolds05sCooldown() async {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.speakReplies = true

        let synth = MockSynthesizer()
        let speaker = ReplySpeaker(settings: settings, synthesizer: synth)
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let sleeper = ControlledSleeper()
        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { await sleeper.sleep($0) },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        var transitions: [Bool] = []
        speaker.onSpeakingChanged = { speaking in
            transitions.append(speaking)
            coordinator.handleReplySpeakingChanged(speaking)
        }

        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(pool.currentlyOpen, 1)
        XCTAssertFalse(store.capturing, "standby must NOT set VoiceModelStore.capturing")

        // Speak reply 1 -> standby closes immediately.
        speaker.speak("Gotowe")
        XCTAssertEqual(transitions, [true])
        XCTAssertEqual(pool.currentlyOpen, 0)
        let u1 = try! XCTUnwrap(synth.spokenUtterances.last)

        // Speak reply 2 while reply 1 is still active -> no false gap, late didCancel for u1 ignored!
        speaker.speak("Drugie zdanie")
        XCTAssertEqual(transitions, [true])
        let u2 = try! XCTUnwrap(synth.spokenUtterances.last)
        synth.simulateDidCancel(u1)
        XCTAssertTrue(speaker.isSpeaking)
        XCTAssertEqual(transitions, [true], "stale didCancel for replaced utterance must be ignored")

        // u2 finishes -> notifies false, standby stays closed during 0.5 s cooldown, then reopens.
        synth.simulateDidFinish(u2)
        XCTAssertEqual(transitions, [true, false])
        XCTAssertEqual(pool.currentlyOpen, 0, "still in 0.5 s post-speech cooldown")
        await until { sleeper.lastRequestedDuration == 0.5 }
        XCTAssertEqual(sleeper.lastRequestedDuration, 0.5)
        sleeper.fireAll()
        await until { pool.currentlyOpen == 1 }
        XCTAssertEqual(pool.currentlyOpen, 1, "reopens after 0.5 s cooldown")

        // Speak reply 3 and stop() -> stop() reports false immediately and starts cooldown.
        speaker.speak("Trzecie")
        XCTAssertEqual(pool.currentlyOpen, 0)
        speaker.stop()
        XCTAssertEqual(transitions, [true, false, true, false])
        XCTAssertEqual(pool.currentlyOpen, 0, "cooldown active after stop()")
        await until { sleeper.pendingCount > 0 }
        sleeper.fireAll()
        await until { pool.currentlyOpen == 1 }
        XCTAssertEqual(pool.currentlyOpen, 1)
    }

    func testK4UpdateQuietAllowsStandbyWatchingAndBlocksStandbyCommand() async {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let studio = GlideStudioMode(defaults: defaults)
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)
        defer { panel.hide() }

        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let store = makeReadyModelStore(parakeetDecoder: { _, _ in .text("Hej Hyperglide") })
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        let quiet = UpdateQuiet(
            settings: settings,
            panel: panel,
            studio: studio,
            voiceModel: store,
            agentIsBusy: { false },
            commandIsBusy: { false },
            voiceIsActive: { coordinator.isStandbyCommandInProgress },
            clip: { nil },
            onboarding: { nil },
            settingsWindow: { nil }
        )

        // Watching ("Czuwam"): updates ARE allowed, Astra clip refusal is nil!
        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(coordinator.standbyPhase, .watching)
        XCTAssertFalse(coordinator.isStandbyCommandInProgress)
        XCTAssertNil(quiet.blocker(for: .prompt), "updates may prompt while watching")
        XCTAssertNil(quiet.blocker(for: .restart), "updates may restart while watching")
        XCTAssertNil(AstraClipPolicy.refusal(settingsBlocker: nil, agentBusy: false, voiceActive: false))

        // Wake phrase heard -> listeningCommand ("Słucham"): updates MUST wait!
        let mic = try! XCTUnwrap(pool.microphones.last)
        mic.feed(Self.silenceSamples(seconds: 0.2))
        mic.feed(Self.speechSamples(seconds: 1.6))
        await coordinator.standbySession.waitForActiveDecode()
        XCTAssertEqual(coordinator.standbyPhase, .listeningCommand)
        XCTAssertTrue(coordinator.isStandbyCommandInProgress)
        XCTAssertEqual(quiet.blocker(for: .prompt), .voice, "updates must wait during standby command")
        XCTAssertEqual(quiet.blocker(for: .restart), .voice, "restart must wait during standby command")
    }

    // MARK: - K5: Menu bar icon always shows open microphone, even when orb is hidden

    func testK5MenuBarIconShowsOpenMicrophoneForStandbyEvenWhenOrbIsHidden() throws {
        usePolishInterface()
        let (settings, defaults, suite) = makeSettings(language: .polish)
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.appearance.showsOrb = false // Orb hidden!

        let studio = GlideStudioMode(defaults: defaults)
        let statusItem = StatusItemController(
            settings: settings,
            hotKeyName: "⌃⌥Space",
            onShowPanel: {},
            onStopTask: {},
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onQuit: {},
            studioMode: studio
        )
        defer { statusItem.removeStatusItemForTesting() }

        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        let panelModel = CommandPanelModel(modelID: settings.barModelID)
        let indicator = ActiveMicrophoneIndicator()
        var cancellables = Set<AnyCancellable>()

        indicator.observeBar(panelModel.$isListening.eraseToAnyPublisher())
        indicator.observeStandby(coordinator.$isStandbyMicrophoneOpen.eraseToAnyPublisher())
        indicator.$isListening
            .removeDuplicates()
            .sink { statusItem.setListening($0) }
            .store(in: &cancellables)

        let menu = try XCTUnwrap(statusItem.menuForTesting)
        func hasItem(_ title: String) -> Bool { menu.items.contains { $0.title == title } }

        // Standby off -> mic off.
        XCTAssertFalse(indicator.isListening)
        XCTAssertTrue(hasItem("Mikrofon wyłączony"))

        // Standby open while orb is hidden -> menu bar MUST show open microphone!
        coordinator.setStandbyEnabled(true)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)
        XCTAssertTrue(indicator.isListening)
        XCTAssertTrue(hasItem("Mikrofon słucha"))
        XCTAssertEqual(statusItem.buttonToolTipForTesting, "Mikrofon słucha")

        // Screen locked -> standby closes mic -> menu bar returns to mic off.
        coordinator.handlePresenceReason(.screenLocked, active: true)
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)
        XCTAssertFalse(indicator.isListening)
        XCTAssertTrue(hasItem("Mikrofon wyłączony"))

        // Screen unlocked -> standby reopens -> menu bar shows mic on again.
        coordinator.handlePresenceReason(.screenLocked, active: false)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)
        XCTAssertTrue(indicator.isListening)
        XCTAssertTrue(hasItem("Mikrofon słucha"))
    }

    // MARK: - Post-audit regression tests (Important #1-#4, #6, #7, #9 + Minor items)

    func testImportant1VoiceLocaleChangeUsesPublisherValueImmediately() {
        let (settings, defaults, suite) = makeSettings(language: .polish)
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.voiceLocale = "pl-PL"

        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        let bridge = VoiceStandbyBridge(microphoneCoordinator: coordinator)
        bridge.observeVoiceSettings(settings)

        coordinator.setStandbyEnabled(true)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)
        XCTAssertEqual(pool.currentlyOpen, 1)

        // Switching Polish -> Japanese MUST immediately pause with .unsupportedLanguage and close the mic
        // (using the emitted publisher value, NOT the stale pre-write `settings.speechLocale`).
        settings.voiceLocale = "ja-JP"
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen, "Japanese is unsupported by Parakeet and must close mic immediately")
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.unsupportedLanguage))
        XCTAssertEqual(pool.currentlyOpen, 0)

        // Switching Japanese -> English MUST immediately clear .unsupportedLanguage and reopen.
        settings.voiceLocale = "en-US"
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen, "English is supported and must reopen immediately")
        XCTAssertFalse(coordinator.standbyPauseReasons.contains(.unsupportedLanguage))
        XCTAssertEqual(pool.currentlyOpen, 1)
    }

    func testImportant2DisconnectedSelectedMicrophonePausesWithNoInputDeviceAndAutoResumes() {
        let builtIn = AudioInputDevice(deviceID: 1, uid: "built-in", name: "MacBook Mic", isDefault: true)
        let headset = AudioInputDevice(deviceID: 2, uid: "usb-headset", name: "USB Headset", isDefault: false)

        // Pure helper: empty UID allows any device; non-empty UID NEVER falls back to another device!
        XCTAssertTrue(AudioInputDevices.isInputDeviceAvailable(uid: "", in: [builtIn]))
        XCTAssertFalse(AudioInputDevices.isInputDeviceAvailable(uid: "", in: []))
        XCTAssertTrue(AudioInputDevices.isInputDeviceAvailable(uid: "usb-headset", in: [builtIn, headset]))
        XCTAssertFalse(AudioInputDevices.isInputDeviceAvailable(uid: "usb-headset", in: [builtIn]))

        let devicesLock = NSLock()
        var connected: [AudioInputDevice] = [builtIn, headset]

        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { uid in
                let current = devicesLock.withLock { connected }
                return AudioInputDevices.isInputDeviceAvailable(uid: uid, in: current)
            },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(
            voiceModel: store,
            localeIdentifier: "pl-PL",
            deviceUID: "usb-headset",
            environment: env
        )

        coordinator.setStandbyEnabled(true)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)
        XCTAssertEqual(pool.microphones.last?.uid, "usb-headset")

        // Unplug selected USB headset while built-in Mac mic stays connected -> MUST pause with .noInputDevice, NEVER open built-in!
        devicesLock.withLock { connected = [builtIn] }
        coordinator.refreshDeviceAvailability()
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)
        XCTAssertEqual(pool.currentlyOpen, 0, "must never silently fall back to built-in mic")
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.noInputDevice))

        // Plug USB headset back in -> automatically resumes on usb-headset!
        devicesLock.withLock { connected = [builtIn, headset] }
        coordinator.refreshDeviceAvailability()
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen)
        XCTAssertEqual(pool.currentlyOpen, 1)
        XCTAssertEqual(pool.microphones.last?.uid, "usb-headset")
    }

    func testImportant3FailedHardwareOpenRetriesThreeTimesWithBackoffThenResumesOnReturnEvent() async {
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let sleeper = ControlledSleeper()
        let store = makeReadyModelStore()

        final class FailCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining: Int
            private var attempts = 0
            init(_ remaining: Int) { self.remaining = remaining }
            var totalAttempts: Int { lock.withLock { attempts } }
            func setRemaining(_ value: Int) { lock.withLock { remaining = value } }
            func consumeFailure() -> Bool {
                lock.withLock {
                    attempts += 1
                    if remaining > 0 {
                        remaining -= 1
                        return true
                    }
                    return false
                }
            }
        }
        let failCounter = FailCounter(4) // Initial attempt + 3 retries all fail.
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in
                if failCounter.consumeFailure() {
                    throw SpeechListenerError.audioEngineFailed("transient wake error")
                }
                return try pool.open(uid: uid, sink: sink, stillWanted: stillWanted)
            },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { await sleeper.sleep($0) },
            replyCooldownSeconds: 0.5,
            openRetryDelays: [1, 3, 10],
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)

        // Attempt 1 fails -> schedules 1 s backoff.
        coordinator.setStandbyEnabled(true)
        await until { sleeper.lastRequestedDuration == 1 }
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.noInputDevice))
        XCTAssertEqual(sleeper.lastRequestedDuration, 1)

        // Retry 1 (after 1 s) fails -> schedules 3 s backoff.
        sleeper.fireAll()
        await until { sleeper.lastRequestedDuration == 3 }
        XCTAssertEqual(sleeper.lastRequestedDuration, 3)

        // Retry 2 (after 3 s) fails -> schedules 10 s backoff.
        sleeper.fireAll()
        await until { sleeper.lastRequestedDuration == 10 }
        XCTAssertEqual(sleeper.lastRequestedDuration, 10)

        // Retry 3 (after 10 s) fails -> exhausted! Stays paused with no more scheduled retries.
        sleeper.fireAll()
        await until { failCounter.totalAttempts >= 4 }
        XCTAssertEqual(failCounter.totalAttempts, 4, "1 initial + 3 retries")
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.noInputDevice))

        // Return event 1 (unlock) -> immediately retries and succeeds!
        coordinator.handlePresenceReason(.screenLocked, active: false)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen, "unlock must retry after exhausted open failure")
        XCTAssertEqual(pool.currentlyOpen, 1)

        // Now test return event 2 (exclusive lease release) after an open failure!
        coordinator.setStandbyEnabled(false)
        failCounter.setRemaining(4)
        let attemptsBeforeSecondRound = failCounter.totalAttempts
        coordinator.setStandbyEnabled(true)
        for expected in [1.0, 3.0, 10.0] {
            await until { sleeper.lastRequestedDuration == expected }
            sleeper.fireAll()
        }
        await until { failCounter.totalAttempts >= attemptsBeforeSecondRound + 4 }
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)
        let lease = coordinator.claimExclusive(.pushToTalk)
        coordinator.releaseExclusive(lease)
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen, "lease release must retry after exhausted open failure")
    }

    func testImportant4UnlockPollingRetriesUpToFiveTimesAndOpensOnlyWhenConfirmedUnlocked() async {
        // Part A: macOS returns locked on unlock + 2 polls, then unlocked on poll 3 -> opens ONLY on poll 3.
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        presence.presence = LiveSystemPresence(screenLocked: true, sessionOnConsole: true, displaysAsleep: false)
        let sleeper = ControlledSleeper()
        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { await sleeper.sleep($0) },
            replyCooldownSeconds: 0.5,
            presenceRetryIntervalSeconds: 1.5,
            maxPresenceRetries: 5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        coordinator.setStandbyEnabled(true)
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)

        // Unlock event arrives while CGSession still reports locked!
        coordinator.handlePresenceReason(.screenLocked, active: false)
        await until { sleeper.lastRequestedDuration == 1.5 }
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen, "must NOT open while live read still says locked")
        XCTAssertEqual(sleeper.lastRequestedDuration, 1.5)

        // Poll 1: still locked.
        sleeper.fireAll()
        await until { sleeper.pendingCount > 0 } // the next poll is scheduled
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)

        // Poll 2: still unknown.
        presence.presence = LiveSystemPresence(screenLocked: nil, sessionOnConsole: nil, displaysAsleep: false)
        sleeper.fireAll()
        await until { sleeper.pendingCount > 0 } // the next poll is scheduled
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)

        // Poll 3: macOS now confirms unlocked -> opens immediately!
        presence.presence = LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false)
        sleeper.fireAll()
        await until { coordinator.isStandbyMicrophoneOpen }
        XCTAssertTrue(coordinator.isStandbyMicrophoneOpen, "must open once confirmed unlocked")
        XCTAssertEqual(pool.currentlyOpen, 1)

        // Part B: Stays unknown forever -> stops after at most 5 retries and NEVER opens!
        var pollSleeps = 0
        let sleeper2 = ControlledSleeper()
        let pool2 = MockHardwarePool()
        let env2 = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool2.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { LiveSystemPresence(screenLocked: nil, sessionOnConsole: nil, displaysAsleep: false) },
            scheduleHardware: { pool2.schedule($0) },
            now: { 0 },
            sleep: { seconds in
                pollSleeps += 1
                await sleeper2.sleep(seconds)
            },
            replyCooldownSeconds: 0.5,
            presenceRetryIntervalSeconds: 1.5,
            maxPresenceRetries: 5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coord2 = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env2)
        coord2.setStandbyEnabled(true)
        coord2.handlePresenceReason(.screenLocked, active: false)
        for poll in 1...5 {
            await until { pollSleeps == poll && sleeper2.pendingCount > 0 }
            sleeper2.fireAll()
        }
        try? await Task.sleep(for: .milliseconds(50)) // a sixth one would show by now
        XCTAssertEqual(pollSleeps, 5, "must stop polling after at most 5 attempts")
        XCTAssertEqual(pool2.openCount, 0, "must never open when presence never confirms unlocked")
    }

    func testImportant6SecondAstraClipAcquiresLeaseOnStartingAndOldClipNeverReleasesNewLease() async {
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        let bridge = VoiceStandbyBridge(microphoneCoordinator: coordinator)
        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(pool.currentlyOpen, 1)

        var shouldRefuseBind = false
        var analysisContinuations: [CheckedContinuation<String, Error>] = []

        let clip = AstraClipController(
            isEnabled: true,
            startCapture: {},
            finishCapture: { ([], Data()) },
            cancelCapture: {},
            rules: nil,
            bindAnalysis: {
                if shouldRefuseBind { throw AstraClipPolicy.Blocked(message: "no account") }
                return { _, _, _ in
                    try await withCheckedThrowingContinuation { cont in
                        analysisContinuations.append(cont)
                    }
                }
            },
            onStatus: { status in
                bridge.handleAstraClipStatusChanged(status)
            }
        )

        // 1. Refused bindAnalysis -> .starting never fires -> NO lease leaked, standby stays OPEN!
        shouldRefuseBind = true
        clip.shortcutPressed()
        clip.shortcutReleased()
        XCTAssertFalse(bridge.hasAstraClipLease)
        XCTAssertEqual(pool.currentlyOpen, 1, "refused Astra bind must not leak a lease")

        // 2. Clip 1 records -> lease held -> release enters .analyzing -> lease released, standby reopens.
        shouldRefuseBind = false
        clip.shortcutPressed()
        await until { clip.status == .recording }
        XCTAssertTrue(bridge.hasAstraClipLease)
        XCTAssertEqual(pool.currentlyOpen, 0, "standby closed while clip 1 records")

        clip.shortcutReleased()
        await until { clip.status == .analyzing }
        XCTAssertFalse(bridge.hasAstraClipLease)
        XCTAssertEqual(pool.currentlyOpen, 1, "standby resumes while clip 1 analyzes")

        // 3. Second clip pressed while clip 1 is still .analyzing!
        // Old clip emits .idle BEFORE new clip emits .starting -> new clip MUST hold the lease and close standby!
        clip.shortcutPressed()
        await until { clip.status == .recording }
        XCTAssertEqual(clip.status, .recording)
        XCTAssertTrue(bridge.hasAstraClipLease, "clip 2 must hold a fresh lease")
        XCTAssertEqual(pool.currentlyOpen, 0, "standby MUST stay closed during clip 2 recording")

        // Clean up clip 2 and pending continuations.
        clip.cancel()
        for cont in analysisContinuations { cont.resume(throwing: CancellationError()) }
        XCTAssertFalse(bridge.hasAstraClipLease)
        XCTAssertEqual(pool.currentlyOpen, 1)
    }

    func testImportant7ReplySpeakerSuppressedOnlyDuringListeningCommandNotDuringWatchingPrefixDecode() async {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.speakReplies = true

        let prefixStarted = SignalBox()
        let releasePrefix = SignalBox()
        let synth = MockSynthesizer()
        let speaker = ReplySpeaker(settings: settings, synthesizer: synth)
        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let store = makeReadyModelStore(parakeetDecoder: { _, _ in
            prefixStarted.signal()
            await releasePrefix.wait()
            return .text("Hej Hyperglide")
        })
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        let bridge = VoiceStandbyBridge(microphoneCoordinator: coordinator)

        coordinator.setStandbyEnabled(true)
        let mic = try! XCTUnwrap(pool.microphones.last)

        // Start ambient speech prefix decode while phase is STILL .watching.
        mic.feed(Self.silenceSamples(seconds: 0.2))
        mic.feed(Self.speechSamples(seconds: 1.6))
        await prefixStarted.wait()

        XCTAssertEqual(coordinator.standbyPhase, StandbyPhase.watching)
        XCTAssertTrue(coordinator.standbySession.engine.isDecoding)
        XCTAssertFalse(
            bridge.shouldSuppressReplySpeech(isVoiceCaptureActive: false, isAstraClipCapturing: false, isStudioActive: false),
            "prefix decode during .watching MUST NOT suppress ReplySpeaker"
        )
        speaker.speak("Odpowiedź podczas czuwania")
        XCTAssertEqual(synth.spokenUtterances.count, 1)
        speaker.stop()

        // Once wake phrase matches -> phase becomes .listeningCommand -> NOW ReplySpeaker IS suppressed!
        releasePrefix.signal()
        await coordinator.standbySession.waitForActiveDecode()
        XCTAssertEqual(coordinator.standbyPhase, StandbyPhase.listeningCommand)
        XCTAssertTrue(
            bridge.shouldSuppressReplySpeech(isVoiceCaptureActive: false, isAstraClipCapturing: false, isStudioActive: false),
            ".listeningCommand must suppress ReplySpeaker"
        )
    }

    func testImportant9VoiceStandbyBridgeWiresShortcutHandoffReplySpeakerAwayAndShutdownOrder() async throws {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.speakReplies = true
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        settings.voiceLocale = "pl-PL"

        let pool = MockHardwarePool()
        let presence = PresenceBox()
        let sleeper = ControlledSleeper()
        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { await sleeper.sleep($0) },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)
        let bridge = VoiceStandbyBridge(microphoneCoordinator: coordinator)

        // (a) Shortcut handoff via bridge.makeSpeechEnvironment() + claimPTTLease(): zero reopen!
        var speechEnv = SpeechEnvironment.live
        speechEnv.requestMicrophone = { .authorized }
        speechEnv.requestSpeechRecognition = { .authorized }
        speechEnv.openMicrophone = { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) }
        speechEnv = bridge.makeSpeechEnvironment(base: speechEnv)
        let speech = SpeechListener(settings: settings, voiceModel: store, environment: speechEnv)

        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(pool.openCount, 1)
        let standbyMic = try XCTUnwrap(pool.microphones.first)

        bridge.claimPTTLease(deviceUID: "")
        speech.preRoll(for: .scheduleHoldTimer(sessionID: 1), allowed: true)
        bridge.discardUnusedHandoff()
        XCTAssertEqual(pool.openCount, 1, "bridge handoff must reuse open standby mic without reopening")
        XCTAssertEqual(standbyMic.replaceCount, 1)
        speech.stop()
        bridge.releasePTTLease()
        XCTAssertEqual(pool.currentlyOpen, 1)

        // (b) ReplySpeaker wired through bridge pauses standby immediately and reopens after cooldown.
        let synth = MockSynthesizer()
        let speaker = ReplySpeaker(settings: settings, synthesizer: synth)
        bridge.wireReplySpeaker(speaker)
        speaker.speak("Cześć")
        XCTAssertEqual(pool.currentlyOpen, 0, "ReplySpeaker signal via bridge must pause standby")
        speaker.stop()
        await until { sleeper.pendingCount > 0 }
        sleeper.fireAll()
        await until { pool.currentlyOpen == 1 }
        XCTAssertEqual(pool.currentlyOpen, 1, "standby reopens after ReplySpeaker cooldown")

        // (c) AwayObserver wired through bridge closes standby on lock and reopens on unlock.
        let wsCenter = NotificationCenter()
        let lockCenter = DistributedNotificationCenter()
        let lockName = Notification.Name("app.glide.test.bridge.lock.\(UUID().uuidString)")
        let unlockName = Notification.Name("app.glide.test.bridge.unlock.\(UUID().uuidString)")
        var resetVoiceCalls = 0
        let away = bridge.makeAwayObserver(
            workspaceCenter: wsCenter,
            lockCenter: lockCenter,
            lockEvent: lockName,
            unlockEvent: unlockName,
            readPresence: { presence.presence },
            onResetVoice: { resetVoiceCalls += 1 }
        )
        defer { away.stop() }

        wsCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(resetVoiceCalls, 1)
        XCTAssertEqual(pool.currentlyOpen, 0, "away signal via bridge must close standby immediately")
        wsCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(pool.currentlyOpen, 1, "return signal via bridge must reopen standby")

        // (d) Minor: bridge.shutdown() shuts down standby BEFORE releasing exclusive leases so no open is triggered!
        bridge.claimPTTLease(deviceUID: "")
        let opensBeforeShutdown = pool.openCount
        bridge.shutdown()
        XCTAssertEqual(pool.openCount, opensBeforeShutdown, "shutdown must NOT transiently reopen standby when releasing leases")
        XCTAssertEqual(pool.currentlyOpen, 0)
        XCTAssertFalse(bridge.hasPTTLease)
    }

    func testImportant9RealAudioTapSwitchReplacesSinkAndTrimsPreHandoffAudio() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))

        func makeBuffer(samples: [Float]) throws -> AVAudioPCMBuffer {
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
            buf.frameLength = AVAudioFrameCount(samples.count)
            let ch = try XCTUnwrap(buf.floatChannelData?[0])
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress { ch.update(from: base, count: samples.count) }
            }
            return buf
        }

        final class SampleCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var _frames = 0
            private var _samples: [Float] = []
            var frames: Int { lock.withLock { _frames } }
            var samples: [Float] { lock.withLock { _samples } }
            func addFrames(_ count: Int) { lock.withLock { _frames += count } }
            func append(_ values: UnsafeBufferPointer<Float>) { lock.withLock { _samples.append(contentsOf: values) } }
        }
        let oldCollector = SampleCollector()
        let oldRecorder = UtteranceRecorder()
        let oldSink = SpeechAudioSink(recorder: oldRecorder, levelHandler: { _ in })
        oldSink.setConsumer { buf in oldCollector.addFrames(Int(buf.frameLength)) }

        let newCollector = SampleCollector()
        let newRecorder = UtteranceRecorder()
        let newSink = SpeechAudioSink(recorder: newRecorder, levelHandler: { _ in })
        newSink.setConsumer { buf in
            if let ch = buf.floatChannelData?[0] {
                newCollector.append(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
            }
        }

        // Fake host-time clock in nanoseconds.
        let cutoffNs: UInt64 = 1_000_000_000 // t = 1.000 s
        let tapSwitch = AudioTapSwitch(sink: oldSink, nowUptimeNs: { cutoffNs })

        // 1. Pre-handoff buffer (0.1 s = 1600 frames of 0.25) goes ONLY to oldSink.
        let preBuf = try makeBuffer(samples: [Float](repeating: 0.25, count: 1600))
        tapSwitch.consume(preBuf, capturedAt: 850_000_000)
        XCTAssertEqual(oldCollector.frames, 1600)
        XCTAssertTrue(newCollector.samples.isEmpty)

        // 2. Replace sink at t = 1.000 s -> oldSink is closed!
        tapSwitch.replaceSink(newSink)

        // 3. Entirely pre-handoff buffer (capturedAt = 0.890 s, duration 0.1 s -> ends at 0.990 s < 1.000 s) is DROPPED!
        let staleBuf = try makeBuffer(samples: [Float](repeating: 0.11, count: 1600))
        tapSwitch.consume(staleBuf, capturedAt: 890_000_000)
        XCTAssertTrue(newCollector.samples.isEmpty, "buffer captured wholly before handoff must be dropped")
        XCTAssertEqual(oldCollector.frames, 1600, "old sink must receive nothing after replaceSink")

        // 4. Straddling buffer (capturedAt = 0.950 s, duration 0.1 s: first 800 frames are 0.33 pre-handoff,
        // last 800 frames are 0.77 post-handoff) -> ONLY the 800 post-handoff frames reach newSink!
        let straddleSamples = [Float](repeating: 0.33, count: 800) + [Float](repeating: 0.77, count: 800)
        let straddleBuf = try makeBuffer(samples: straddleSamples)
        tapSwitch.consume(straddleBuf, capturedAt: 950_000_000)
        XCTAssertEqual(newCollector.samples.count, 800, "pre-handoff prefix of straddling buffer must be trimmed")
        XCTAssertTrue(newCollector.samples.allSatisfy { abs($0 - 0.77) < 0.001 }, "no pre-handoff samples may leak into newSink")
        XCTAssertEqual(oldCollector.frames, 1600, "old sink still receives nothing")

        // 5. Subsequent post-handoff buffer arrives intact at newSink.
        let postBuf = try makeBuffer(samples: [Float](repeating: 0.5, count: 1600))
        tapSwitch.consume(postBuf, capturedAt: 1_050_000_000)
        XCTAssertEqual(newCollector.samples.count, 2400)
    }

    func testImportant9SecondLivePresenceCheckRightBeforeHardwareOpenBlocksStaleOpen() {
        let pool = MockHardwarePool()
        pool.setDeferHardware(true)
        let presence = PresenceBox()
        // First read (main actor): UNLOCKED!
        presence.presence = LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false)

        let store = makeReadyModelStore()
        let env = MicrophoneCoordinatorEnvironment(
            openMicrophone: { uid, sink, stillWanted in try pool.open(uid: uid, sink: sink, stillWanted: stillWanted) },
            microphoneAllowed: { true },
            hasInputDevice: { _ in true },
            readLivePresence: { presence.presence },
            scheduleHardware: { pool.schedule($0) },
            now: { 0 },
            sleep: { _ in },
            replyCooldownSeconds: 0.5,
            deliverActivitySynchronously: true,
            observeSystemAudioDevices: false
        )
        let coordinator = MicrophoneCoordinator(voiceModel: store, localeIdentifier: "pl-PL", environment: env)

        // Enables standby -> main-actor check passes -> schedules hardware open block.
        coordinator.setStandbyEnabled(true)
        XCTAssertEqual(pool.openCount, 0)

        // Screen locks BEFORE the hardware queue runs (even without any notification reaching main actor yet!).
        presence.presence = LiveSystemPresence(screenLocked: true, sessionOnConsole: true, displaysAsleep: false)

        // Drain hardware queue -> second live presence check right before openMicrophone MUST block the open!
        pool.drainDeferred()
        XCTAssertEqual(pool.openCount, 0, "second live presence check on hardware queue must prevent opening locked Mac mic")
        XCTAssertFalse(coordinator.isStandbyMicrophoneOpen)
        XCTAssertTrue(coordinator.standbyPauseReasons.contains(.screenLocked))
    }

    func testMinorStatusItemStopDisabledDuringPassiveStandbyAndModelLoadingReasonIsDistinct() throws {
        usePolishInterface()
        let (settings, defaults, suite) = makeSettings(language: .polish)
        defer { defaults.removePersistentDomain(forName: suite) }
        let studio = GlideStudioMode(defaults: defaults)
        let standbyUI = StandbyUIState()
        standbyUI.announce = { _ in }

        let statusItem = StatusItemController(
            settings: settings, hotKeyName: "⌃⌥Space",
            onShowPanel: {}, onStopTask: {}, onNewConversation: {},
            onSettings: {}, onSetup: {}, onQuit: {},
            studioMode: studio, standby: standbyUI
        )
        defer { statusItem.removeStatusItemForTesting() }
        let menu = try XCTUnwrap(statusItem.menuForTesting)
        func stopItem() -> NSMenuItem? { menu.items.first { $0.title == "Zatrzymaj zadanie" } }

        // Passive standby watching -> mic indicator is ON, but "Zatrzymaj zadanie" MUST be DISABLED!
        standbyUI.update(enabled: true, microphoneOpen: true, phase: .watching, pauseReasons: [], announceTransition: false)
        statusItem.setListening(true)
        statusItem.menuWillOpen(menu)
        XCTAssertEqual(stopItem()?.isEnabled, false, "Stop Task must be disabled during passive standby watching")

        // Wake phrase heard (.listeningCommand) -> NOW "Zatrzymaj zadanie" IS enabled!
        standbyUI.update(enabled: true, microphoneOpen: true, phase: .listeningCommand, pauseReasons: [], announceTransition: false)
        statusItem.menuWillOpen(menu)
        XCTAssertEqual(stopItem()?.isEnabled, true, "Stop Task must be enabled while listening for a standby command")

        // Back to passive watching with busy agent task -> enabled!
        standbyUI.update(enabled: true, microphoneOpen: true, phase: .watching, pauseReasons: [], announceTransition: false)
        statusItem.setBusy(true)
        statusItem.menuWillOpen(menu)
        XCTAssertEqual(stopItem()?.isEnabled, true, "Stop Task must be enabled when an agent task is running")
        statusItem.setBusy(false)
        statusItem.menuWillOpen(menu)
        XCTAssertEqual(stopItem()?.isEnabled, false)

        // Pause reason during model loading is `.modelLoading` ("ładuję model mowy"), NOT `.modelNotReady` ("nie ma modelu").
        let loadingStore = VoiceModelStore(
            selection: .parakeetV3,
            loader: { _, _ in
                try await Task.sleep(for: .seconds(10))
                return { _, _ in .text("") }
            },
            isDownloaded: { _, _ in true },
            perf: PerfTrace(isEnabled: { false }),
            observeMemoryPressure: false
        )
        let coord = MicrophoneCoordinator(
            voiceModel: loadingStore,
            localeIdentifier: "pl-PL",
            environment: MicrophoneCoordinatorEnvironment(
                openMicrophone: { _, _, _ in throw CancellationError() },
                microphoneAllowed: { true },
                hasInputDevice: { _ in true },
                readLivePresence: { LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false) },
                scheduleHardware: { $0() },
                now: { 0 },
                sleep: { _ in },
                replyCooldownSeconds: 0.5,
                deliverActivitySynchronously: true,
                observeSystemAudioDevices: false
            )
        )
        coord.setStandbyEnabled(true)
        XCTAssertTrue(coord.standbyPauseReasons.contains(.modelLoading))
        XCTAssertFalse(coord.standbyPauseReasons.contains(.modelNotReady))
        XCTAssertEqual(
            StandbyPauseReason.primary(in: coord.standbyPauseReasons).map { L10n.tr($0.localizationKey) },
            "ładuję model mowy"
        )
        loadingStore.cancelParakeetStandbyPreparation()
    }
}
