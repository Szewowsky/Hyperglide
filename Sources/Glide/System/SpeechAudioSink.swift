import Accelerate
import AVFoundation
import Foundation
import GlideCore

/// Bridges the audio tap thread and the main actor: hands each captured buffer to the current
/// recognizer (`setConsumer`), turns buffers into a smoothed 0...1 input level at about 20 Hz, keeps a
/// simple voice-activity signal (energy well above an adaptive noise floor) and, when the final text
/// comes from the on-device model, records the audio for it (`UtteranceRecorder`).
final class SpeechAudioSink: @unchecked Sendable {
    typealias Consumer = @Sendable (AVAudioPCMBuffer) -> Void

    /// What was heard so far, counted in audio rather than by the clock: a late buffer is not silence.
    struct Activity: Equatable {
        /// Cumulative audio duration processed on this sink (seconds).
        var totalSeconds: TimeInterval = 0
        /// Goes up with every window that sounds like speech.
        var voicedWindows = 0
        var voicedSeconds: TimeInterval = 0
        /// Quiet audio since the last such window (infinite when there was none).
        var silence: TimeInterval = .infinity
        /// How far the loudest window since `forgetLoudest()` rose above the noise floor, on the 0...1 level scale.
        var loudest: Float = 0
        var sounds = Sounds()
    }

    /// Everything the room itself doesn't make, also what is too soft to count as voice: a recognizer may still hear words in it.
    /// Counted since `forgetSounds()` or the last pause, whichever came later.
    struct Sounds: Equatable {
        /// Stillness this long means that somebody who spoke has finished.
        var pause: TimeInterval = UtteranceAudioWindow.preRollSeconds
        var seconds: TimeInterval = 0
        /// Where the first of them began, on the sink's audio time. Tells one stretch from the next.
        var start: TimeInterval = .infinity
        var stillness: TimeInterval = .infinity
        /// All of them since the microphone opened. Nothing forgets these.
        var total: TimeInterval = 0
        /// Those since the last voice, and where they began: the words of that voice are not among them. A click is no voice, so
        /// one in the middle of a soft sentence doesn't hide it.
        private(set) var sinceVoice: (seconds: TimeInterval, start: TimeInterval) = (0, .infinity)
        /// How long the voice has lasted without a still moment.
        private var voice: TimeInterval = 0
        /// More than a click, and no pause since: a sentence may be under way.
        var mayBeSpeech: Bool { seconds >= UtteranceEnd.shortestSpeech && stillness < pause }

        mutating func add(_ seconds: TimeInterval, at position: TimeInterval, isVoice: Bool) {
            if self.seconds == 0 || stillness >= pause { (self.seconds, start) = (0, position) }
            if sinceVoice.seconds == 0 || stillness >= pause { sinceVoice = (0, position) }
            self.seconds += seconds
            total += seconds
            sinceVoice.seconds += seconds
            voice = (stillness > 0 ? 0 : voice) + (isVoice ? seconds : 0)
            if voice >= UtteranceEnd.shortestSpeech { sinceVoice = (0, .infinity) }
            stillness = 0
        }

        /// Keeps only the sounds that may begin the next sentence.
        /// - Parameter known: When the last words came, if later sounds can't be in them, however loud they were.
        mutating func forgetWords(known: Known?) {
            let unknown = known.map { min(seconds, total - $0.sounds) } ?? 0
            guard stillness < pause, unknown > 0 || sinceVoice.seconds > 0 else { return forget() }
            start = min(sinceVoice.start, known.map { unknown > 0 ? max(start, $0.at) : .infinity } ?? .infinity)
            seconds = max(sinceVoice.seconds, unknown)
        }

        mutating func forget() {
            (seconds, start) = (0, .infinity)
            sinceVoice = (0, .infinity)
        }

        /// A moment on the sink's audio time, and `total` then.
        struct Known { var at: TimeInterval = 0, sounds: TimeInterval = 0 }

        static func == (a: Sounds, b: Sounds) -> Bool {
            (a.pause, a.seconds, a.start, a.stillness, a.total) == (b.pause, b.seconds, b.start, b.stillness, b.total)
        }
    }

    /// Seconds between level updates.
    private static let levelInterval: TimeInterval = 0.05
    /// How far above the noise floor (on the 0...1 level scale, ~7.5 dB) counts as voice.
    private static let voiceMargin: Float = 0.15
    /// Per-window rate at which the noise floor creeps up toward louder steady noise.
    private static let noiseFloorRise: Float = 0.01
    /// How far above the room (dB) a window counts as a sound (`Sounds`).
    private static let soundMargin: Float = 3
    /// The room can't be louder than this (dBFS) when the microphone opens: somebody may be speaking softly already.
    private static let loudestQuietRoom: Float = -60
    /// Digital silence is no room to compare with.
    private static let quietestRoom: Float = -70

    private let levelHandler: @Sendable (Float) -> Void
    private let activityHandler: (@Sendable () -> Void)?
    private let recorder: UtteranceRecorder?
    /// The recording this sink belongs to; the recorder ignores it once that was erased.
    private let recording: Int?
    private let maxInitialNoiseFloor: Float
    private let standbyPreRollSeconds: TimeInterval?
    private let deliverActivitySynchronously: Bool
    private let perf: PerfTrace
    /// The capture this sink was made for.
    private let capture: PerfTrace.ID?
    private let now: @Sendable () -> TimeInterval
    /// Held while one buffer is handed on (consumer, then recorder), so that `setConsumer` and `close` return only
    /// once the consumer they replace has had its last buffer, and a buffer that came in before them never reaches
    /// the next one. Taken before `lock`; whoever holds it never waits for the main queue. A consumer must not call
    /// back into the sink.
    private let delivery = NSLock()
    // Guarded by `delivery`.
    private var consumer: Consumer?
    private var rawPreRoll: RawPreRollRing?
    /// Guards the meter: reads from the main actor never wait for a consumer.
    private let lock = NSLock()
    // Guarded by `lock`.
    private var smoothedLevel: Float = 0
    private var lastLevelDue: TimeInterval = 0
    private var noiseFloor: Float?
    /// As `noiseFloor`, in dBFS and without the lower end of the level scale.
    private var room = loudestQuietRoom
    private var lastVoiceTime: TimeInterval = -.infinity
    private var _activity = Activity()
    private var standbyCaptureMode: StandbyCaptureMode = .off
    /// Audio-time countdown during which standby ignores voice energy (prevents the wake-only cue sound from
    /// feeding back into the open microphone as speech).
    private var standbyVoiceSuppressionRemaining: TimeInterval = 0
    private var _levelUpdatesDispatched = 0
    private var receivedAudio = false
    private var closed = false
    /// When the last buffer's last sample was recorded, on `DispatchTime`'s clock; nil when the tap didn't say.
    private var capturedUntil: UInt64?
    /// Where the voice began that ended standby's silence.
    private var voiceStart: TimeInterval = -.infinity
    private var _mark: (position: TimeInterval, sounds: Sounds)?

    /// - Parameter maxInitialNoiseFloor: The highest level (0...1) the first window may set the noise floor to.
    ///   Someone already talking when the microphone opens would otherwise pass for the room's noise.
    /// - Parameter standbyPreRollSeconds: When non-nil, enables standby silence gating: in `.silent` and `.draining`
    ///   modes only levels are measured, raw audio waits in a small pre-roll ring (no resampling), and 20 Hz level
    ///   updates stay off.
    /// - Parameter pause: `Sounds.pause`. Infinite for a hold, which is one utterance however long the user pauses in it.
    /// - Parameter deliverActivitySynchronously: Calls `activityHandler` inline instead of hopping to the main queue
    ///   (for deterministic faster-than-real-time tests running on `@MainActor`).
    /// - Parameter activityHandler: Called on the main queue after each buffer, once it is recorded.
    init(recorder: UtteranceRecorder?, maxInitialNoiseFloor: Float = 1, perf: PerfTrace = .shared,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         standbyPreRollSeconds: TimeInterval? = nil,
         pause: TimeInterval = UtteranceAudioWindow.preRollSeconds,
         deliverActivitySynchronously: Bool = false,
         activityHandler: (@Sendable () -> Void)? = nil,
         levelHandler: @escaping @Sendable (Float) -> Void) {
        self.perf = perf
        self.capture = perf.capture
        self.now = now
        self.recorder = recorder
        self.recording = recorder?.recording
        self.maxInitialNoiseFloor = maxInitialNoiseFloor
        self.standbyPreRollSeconds = standbyPreRollSeconds
        self.deliverActivitySynchronously = deliverActivitySynchronously
        self.activityHandler = activityHandler
        self.levelHandler = levelHandler
        _activity.sounds.pause = pause
    }

    var activity: Activity { lock.withLock { _activity } }
    /// Audio recorded up to now, on the same scale as `Activity.totalSeconds`: also what the tap hasn't delivered yet.
    var capturedSeconds: TimeInterval { lock.withLock { captured } }
    // With `lock` held.
    private var captured: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        guard let capturedUntil, now > capturedUntil else { return _activity.totalSeconds }
        // A tap that stopped delivering has nothing more under way.
        return _activity.totalSeconds + min(0.5, Double(now - capturedUntil) / 1_000_000_000)
    }

    /// The sounds so far belong to something that was thrown away.
    func forgetSounds() { lock.withLock { _activity.sounds.forget() } }

    /// The words so far were read. What sounded after them stays, because it may begin the next sentence (`Sounds.forgetWords`).
    /// The mark keeps the same, or it would no longer know the sentence that goes on (`voiceBeganBeforeMark`).
    /// - Returns: The activity right after that. Without any sounds left, `sounds.seconds` is 0.
    @discardableResult
    func forgetWords(known: Sounds.Known? = nil) -> Activity {
        lock.withLock {
            _activity.sounds.forgetWords(known: known)
            _mark?.sounds.forgetWords(known: known)
            return _activity
        }
    }

    /// Remembers this moment for `voiceBeganBeforeMark`.
    func mark() { lock.withLock { _mark = (captured, _activity.sounds) } }

    /// Whether the words of the voice that ended standby's silence may have begun before `mark()`, however late anyone asks.
    /// - Parameter preRoll: How far before that voice its words may begin: they may have been too soft at first.
    func voiceBeganBeforeMark(preRoll: TimeInterval) -> Bool {
        lock.withLock {
            guard let mark = _mark else { return false }
            if voiceStart < mark.position { return true }
            return mark.sounds.mayBeSpeech && mark.sounds.start == _activity.sounds.start && voiceStart - preRoll < mark.position
        }
    }
    /// Total 20 Hz UI level updates dispatched since creation (zero while standby stays silent).
    var levelUpdatesDispatched: Int { lock.withLock { _levelUpdatesDispatched } }
    /// True when the raw standby pre-roll ring currently holds any non-zero sample.
    var preRollContainsNonZeroSamples: Bool { delivery.withLock { rawPreRoll?.containsNonZeroSamples ?? false } }
    func forgetLoudest() { lock.withLock { _activity.loudest = 0 } }

    /// Switches standby gating between silent pre-roll, active recording, and non-wake draining.
    func setStandbyCaptureMode(_ mode: StandbyCaptureMode) {
        lock.withLock { standbyCaptureMode = mode }
    }

    /// Suppresses standby voice detection for `seconds` of incoming audio (e.g. while the wake-only cue plays)
    /// so speaker feedback can never trigger command capture or enter the utterance buffer.
    func suppressStandbyVoice(for seconds: TimeInterval) {
        guard seconds > 0 else { return }
        lock.withLock { standbyVoiceSuppressionRemaining = max(standbyVoiceSuppressionRemaining, seconds) }
    }

    /// Zeroes the small standby pre-roll buffer in memory.
    func clearStandbyPreRoll() {
        delivery.withLock { rawPreRoll?.clear() }
    }

    /// Ignores every buffer from now on. Waits for a buffer already being handed on.
    func close() {
        // The replaced consumer is released after the lock, so nothing it holds is freed while the tap waits.
        _ = delivery.withLock { () -> Consumer? in
            rawPreRoll?.clear()
            lock.withLock { closed = true }
            defer { consumer = nil }
            return consumer
        }
    }

    /// Where captured audio goes (nil: nowhere, e.g. while a recognizer restarts). Once this returns, the replaced
    /// consumer gets nothing more. Waits for a buffer already being handed on.
    func setConsumer(_ consumer: Consumer?) {
        _ = delivery.withLock { () -> Consumer? in
            defer { self.consumer = consumer }
            return self.consumer
        }
    }

    /// True if a buffer within the last `interval` seconds contained voice-level energy.
    func heardVoice(within interval: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return now() - lastVoiceTime < interval
    }

    /// Seconds since a buffer last contained voice-level energy (infinite when none did).
    var silence: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return now() - lastVoiceTime
    }

    /// Buffers can be shorter than a meter window. Count their duration so a key click or
    /// a 110 ms start cue alone cannot qualify for a model-only transcription.
    var hasMeaningfulSpeech: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _activity.voicedSeconds >= 0.15
    }

    /// Times a part of opening the microphone that feeds this sink.
    func timed<T>(_ stage: PerfTrace.Stage, _ work: () throws -> T) rethrows -> T {
        let span = perf.begin(stage, in: capture)
        defer { perf.end(span) }
        return try work()
    }

    /// The microphone that feeds this sink is live.
    func microphoneRuns() { perf.mark(.micRunning, in: capture) }

    /// When the tap's buffer began, on `PerfTrace`'s clock.
    static func uptime(of time: AVAudioTime) -> UInt64? {
        guard time.isHostTimeValid else { return nil }
        return UInt64(AVAudioTime.seconds(forHostTime: time.hostTime) * 1_000_000_000)
    }

    /// Called on the tap's thread for every captured buffer.
    /// - Parameter capturedAt: When its first sample was recorded (`uptime(of:)`); it is delivered once it is full.
    func consume(_ buffer: AVAudioPCMBuffer, capturedAt: UInt64? = nil) {
        // The buffer is taken in here, before its levels are worked out: a `setConsumer` or `close` that returns while
        // they are must not hand it to the next consumer. The meter's `lock` is not held for that work.
        delivery.lock()
        let windows = Self.windowLevels(of: buffer)
        let windowFrames = Self.windowFrames(for: buffer.format)
        let bufferSeconds = buffer.format.sampleRate > 0 ? Double(buffer.frameLength) / buffer.format.sampleRate : 0
        let now = self.now()
        var updates: [(delay: TimeInterval, level: Float)] = []
        var voicedOffsets: [Int] = []

        lock.lock()
        guard !closed else {
            lock.unlock()
            delivery.unlock()
            return
        }
        let isFirstBuffer = !receivedAudio
        receivedAudio = true
        let consumer = self.consumer
        let bufferStart = _activity.totalSeconds
        _activity.totalSeconds += bufferSeconds
        capturedUntil = capturedAt.map { $0 + UInt64(bufferSeconds * 1_000_000_000) }

        let isStandby = standbyPreRollSeconds != nil
        let isCueSuppressed: Bool
        if isStandby && standbyVoiceSuppressionRemaining > 0 {
            standbyVoiceSuppressionRemaining = max(0, standbyVoiceSuppressionRemaining - bufferSeconds)
            isCueSuppressed = true
        } else {
            isCueSuppressed = false
        }
        let emitLevels: Bool
        if isStandby {
            if case .capturing(let emit) = standbyCaptureMode {
                emitLevels = emit && !isCueSuppressed
            } else {
                emitLevels = false
            }
        } else {
            emitLevels = true
        }

        // macOS usually delivers ~100 ms buffers; each is split into 50 ms windows whose levels
        // are spread out over time, so the meter moves at ~20 Hz instead of ~10 Hz.
        for (index, decibels) in windows.enumerated() {
            let raw = Self.normalizedLevel(decibels: decibels)
            let offset = index * windowFrames
            let seconds = Double(min(windowFrames, Int(buffer.frameLength) - offset)) / buffer.format.sampleRate
            if isCueSuppressed {
                _activity.silence += seconds
                _activity.sounds.stillness += seconds
                continue
            }
            let loudness = max(decibels, Self.quietestRoom)
            room = loudness < room ? loudness : room + (loudness - room) * Self.noiseFloorRise
            // The floor follows quiet windows down at once and louder steady noise up slowly.
            let floor = noiseFloor.map { raw < $0 ? raw : $0 + (raw - $0) * Self.noiseFloorRise }
                ?? min(raw, maxInitialNoiseFloor)
            noiseFloor = floor
            _activity.loudest = max(_activity.loudest, raw - floor)
            let isVoice = raw > floor + Self.voiceMargin
            let position = bufferStart + Double(offset) / buffer.format.sampleRate
            if loudness > room + Self.soundMargin {
                _activity.sounds.add(seconds, at: position, isVoice: isVoice)
            } else {
                _activity.sounds.stillness += seconds
            }
            // Recorded before the mark, for the most part, and delivered after it.
            if let mark = _mark, position + seconds / 2 < mark.position { _mark?.sounds = _activity.sounds }
            if isVoice {
                lastVoiceTime = now
                _activity.voicedWindows += 1
                _activity.voicedSeconds += seconds
                _activity.silence = 0
                voicedOffsets.append(offset)
            } else {
                _activity.silence += seconds
            }
            if emitLevels {
                // Fast attack, slower release: the meter jumps with speech and settles gently.
                smoothedLevel += (raw - smoothedLevel) * (raw > smoothedLevel ? 0.6 : 0.25)
                let due = now + Double(index) * Self.levelInterval
                if due - lastLevelDue >= Self.levelInterval * 0.9 {
                    lastLevelDue = due
                    updates.append((due - now, smoothedLevel))
                }
            }
        }

        var standbyAction: StandbyBufferAction = .normal
        if let preRollSeconds = standbyPreRollSeconds {
            if standbyCaptureMode == .off {
                standbyAction = .off
            } else if isCueSuppressed {
                // Keep audio-time notifications flowing during follow-up without recording cue speaker bleed.
                let notify: Bool
                if case .silent(let notifyActivity) = standbyCaptureMode { notify = notifyActivity } else { notify = false }
                standbyAction = .cueSuppressed(notifyActivity: notify)
            } else {
                switch standbyCaptureMode {
                case .off:
                    standbyAction = .off
                case .silent(let notifyActivity):
                    if voicedOffsets.isEmpty {
                        standbyAction = .silentPreRoll(seconds: preRollSeconds, notifyActivity: notifyActivity)
                    } else {
                        // Promote to capturing immediately so the next buffer before main-actor runs is not dropped.
                        standbyCaptureMode = .capturing(emitLevels: false)
                        voiceStart = bufferStart + Double(voicedOffsets[0]) / buffer.format.sampleRate
                        standbyAction = .flushPreRollAndRecord
                    }
                case .draining:
                    standbyAction = .draining(seconds: preRollSeconds, hasVoice: !voicedOffsets.isEmpty)
                case .capturing:
                    standbyAction = .recordAndNotify
                }
            }
        }
        if !updates.isEmpty {
            _levelUpdatesDispatched += updates.count
        }
        lock.unlock()

        if isFirstBuffer && !isStandby {
            if let capturedAt { perf.mark(.audioFirstSample, in: capture, at: capturedAt) }
            perf.mark(.audioFirstBuffer, in: capture)
        }
        consumer?(buffer)

        var shouldNotifyActivity = true
        switch standbyAction {
        case .off:
            rawPreRoll?.clear()
            shouldNotifyActivity = false
        case .normal, .recordAndNotify:
            recorder?.record(buffer, voicedFrameOffsets: voicedOffsets, recording: recording)
        case .silentPreRoll(let seconds, let notifyActivity):
            appendRawPreRoll(buffer, maxSeconds: seconds)
            shouldNotifyActivity = notifyActivity
        case .flushPreRollAndRecord:
            if let flushed = rawPreRoll?.takeAsBuffer() {
                recorder?.record(flushed, voicedFrameOffsets: [], recording: recording)
            }
            recorder?.record(buffer, voicedFrameOffsets: voicedOffsets, recording: recording)
        case .draining(let seconds, let hasVoice):
            if hasVoice {
                rawPreRoll?.clear()
                shouldNotifyActivity = false
            } else {
                appendRawPreRoll(buffer, maxSeconds: seconds)
                shouldNotifyActivity = true
            }
        case .cueSuppressed(let notifyActivity):
            rawPreRoll?.clear()
            shouldNotifyActivity = notifyActivity
        }
        delivery.unlock()

        if shouldNotifyActivity, let activityHandler {
            if deliverActivitySynchronously {
                activityHandler()
            } else {
                DispatchQueue.main.async(execute: activityHandler)
            }
        }

        guard !updates.isEmpty else { return }
        let handler = levelHandler
        for update in updates {
            let level = update.level
            if update.delay <= 0 {
                DispatchQueue.main.async { handler(level) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + update.delay) { handler(level) }
            }
        }
    }

    private enum StandbyBufferAction {
        case off
        case normal
        case silentPreRoll(seconds: TimeInterval, notifyActivity: Bool)
        case flushPreRollAndRecord
        case draining(seconds: TimeInterval, hasVoice: Bool)
        case recordAndNotify
        case cueSuppressed(notifyActivity: Bool)
    }

    // Called with `delivery` held.
    private func appendRawPreRoll(_ buffer: AVAudioPCMBuffer, maxSeconds: TimeInterval) {
        if rawPreRoll == nil || rawPreRoll?.matches(format: buffer.format, seconds: maxSeconds) == false {
            rawPreRoll?.clear()
            rawPreRoll = RawPreRollRing(format: buffer.format, seconds: maxSeconds)
        }
        rawPreRoll?.append(buffer)
    }

    private static func windowFrames(for format: AVAudioFormat) -> Int {
        max(1, Int(format.sampleRate * levelInterval))
    }

    /// In dBFS. An interface can carry the microphone on a channel other than the first.
    private static func windowLevels(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channels = buffer.floatChannelData, buffer.format.channelCount > 0 else { return [] }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }
        let count = Int(buffer.format.channelCount)
        let stride = buffer.stride
        let windowFrames = windowFrames(for: buffer.format)

        var levels: [Float] = []
        levels.reserveCapacity(frames / windowFrames + 1)
        var start = 0
        while start < frames {
            var end = min(frames, start + windowFrames)
            // A few leftover frames say nothing about loudness (one near zero would pass for a silent room): they
            // belong to the window before them.
            if frames - end < windowFrames / 5 { end = frames }
            var peakPower: Float = 0
            let length = end - start
            for channel in 0..<count {
                let samples = channels[channel]
                var power: Float = 0
                if stride == 1 {
                    vDSP_svesq(samples.advanced(by: start), 1, &power, vDSP_Length(length))
                } else {
                    for i in start..<end {
                        let sample = samples[i * stride]
                        power += sample * sample
                    }
                }
                peakPower = max(peakPower, power)
            }
            levels.append(10 * log10(peakPower / Float(length)))
            start = end
        }
        return levels
    }

    /// Maps -50...0 dBFS onto a scale that follows perceived loudness: room noise sits near 0 and
    /// normal speech lands around the middle.
    private static func normalizedLevel(decibels: Float) -> Float {
        min(1, max(0, (decibels + 50) / 50))
    }
}

/// Fixed-capacity raw PCM ring buffer holding the last ~0.5 s of unconverted audio in standby silence.
/// Avoids running `AVAudioConverter` on silent buffers and zeroes its backing storage on clear.
private struct RawPreRollRing {
    let sampleRate: Double
    let channelCount: Int
    let seconds: TimeInterval
    let capacity: Int
    private var channels: [[Float]]
    private var head = 0
    private var count = 0

    init?(format: AVAudioFormat, seconds: TimeInterval) {
        guard format.sampleRate > 0, format.channelCount > 0, seconds > 0 else { return nil }
        self.sampleRate = format.sampleRate
        self.channelCount = Int(format.channelCount)
        self.seconds = seconds
        self.capacity = max(1, Int((format.sampleRate * seconds).rounded(.up)))
        self.channels = Array(repeating: [Float](repeating: 0, count: capacity), count: channelCount)
    }

    func matches(format: AVAudioFormat, seconds: TimeInterval) -> Bool {
        format.sampleRate == sampleRate && Int(format.channelCount) == channelCount && seconds == self.seconds
    }

    var containsNonZeroSamples: Bool {
        channels.contains { $0.contains { $0 != 0 } }
    }

    mutating func append(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let stride = buffer.stride
        let skip = max(0, frames - capacity)
        let copyCount = frames - skip
        let startHead = head

        for ch in 0..<min(channelCount, Int(buffer.format.channelCount)) {
            let src = data[ch]
            var dstIndex = startHead
            channels[ch].withUnsafeMutableBufferPointer { dst in
                if stride == 1, let base = dst.baseAddress {
                    let firstPart = min(copyCount, capacity - dstIndex)
                    if firstPart > 0 {
                        base.advanced(by: dstIndex).update(from: src.advanced(by: skip), count: firstPart)
                    }
                    let remainder = copyCount - firstPart
                    if remainder > 0 {
                        base.update(from: src.advanced(by: skip + firstPart), count: remainder)
                    }
                } else {
                    for i in 0..<copyCount {
                        dst[dstIndex] = src[(skip + i) * stride]
                        dstIndex += 1
                        if dstIndex == capacity { dstIndex = 0 }
                    }
                }
            }
        }

        head = (startHead + copyCount) % capacity
        count = min(capacity, count + copyCount)
    }

    /// Materializes stored pre-roll as a non-interleaved Float32 buffer and immediately zeroes the ring.
    mutating func takeAsBuffer() -> AVAudioPCMBuffer? {
        guard count > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: AVAudioChannelCount(channelCount), interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let dstChannels = buffer.floatChannelData else {
            clear()
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(count)
        let start = (head - count + capacity) % capacity
        let firstPart = min(count, capacity - start)
        let remainder = count - firstPart

        for ch in 0..<channelCount {
            channels[ch].withUnsafeBufferPointer { src in
                let dst = dstChannels[ch]
                if firstPart > 0, let base = src.baseAddress {
                    dst.update(from: base.advanced(by: start), count: firstPart)
                }
                if remainder > 0, let base = src.baseAddress {
                    dst.advanced(by: firstPart).update(from: base, count: remainder)
                }
            }
        }
        clear()
        return buffer
    }

    mutating func clear() {
        for ch in 0..<channelCount {
            channels[ch].withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        }
        head = 0
        count = 0
    }
}

/// Converts a stream of captured buffers to one format, keeping the resampler's state between
/// buffers. Rebuilds itself when the input format changes (another microphone). Not thread-safe.
final class StreamingAudioConverter {
    let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    init(outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
    }

    /// Forgets the resampler's state: the next buffer starts a new stream.
    func reset() {
        converter = nil
        inputFormat = nil
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        if inputFormat != buffer.format {
            inputFormat = buffer.format
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
            // Several input channels (an aggregate device) are mixed rather than all but one dropped.
            converter?.downmix = true
        }
        guard let converter else { return nil }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

/// Keeps the last 35 s of microphone audio as 16 kHz mono Float32 and remembers where the current
/// utterance began, so a finished utterance can be transcribed again by the on-device model.
/// `record` runs on the tap's thread; everything else on the main actor. One recorder serves every listening
/// session: `erase` ends one and makes room for the next without allocating the buffer again.
final class UtteranceRecorder: @unchecked Sendable {
    static let sampleRate = 16_000

    private let lock = NSLock()
    // Guarded by `lock`.
    private var ring = AudioRing(capacity: Int(UtteranceAudioWindow.maxSeconds) * UtteranceRecorder.sampleRate)
    private let converter = StreamingAudioConverter(
        outputFormat: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(UtteranceRecorder.sampleRate),
                                    channels: 1, interleaved: false)!)
    private var utteranceStart: Int64 = 0
    private var firstVoice: Int64?
    /// Where `peekUtterance` last stopped reading, and the first voice after that.
    private var peekEnd: Int64?
    private var firstVoiceAfterPeek: Int64?
    private var _recording = 0
    private var _conversionsPerformed = 0

    /// Identifies what is being recorded now; `erase` changes it.
    var recording: Int { lock.withLock { _recording } }
    var isErased: Bool { lock.withLock { ring.totalWritten == 0 } }
    /// True when any sample slot in the 35 s ring is non-zero (used to verify zeroing).
    var containsNonZeroSamples: Bool { lock.withLock { ring.containsNonZeroSamples } }
    /// Number of buffers resampled through `AVAudioConverter` (stays zero during standby silence).
    var conversionsPerformed: Int { lock.withLock { _conversionsPerformed } }
    /// Length of the current utterance so far.
    var utteranceSeconds: Double {
        lock.withLock { Double(ring.totalWritten - utteranceStart) / Double(Self.sampleRate) }
    }
    /// Seconds of audio recorded since the first voiced window in this utterance, or nil if none.
    var secondsSinceFirstVoice: Double? {
        lock.withLock {
            guard let firstVoice else { return nil }
            return max(0, Double(ring.totalWritten - firstVoice) / Double(Self.sampleRate))
        }
    }
    /// Whether any voiced window was recorded in the current utterance.
    var hasDetectedVoice: Bool {
        lock.withLock { firstVoice != nil }
    }

    /// Wipes the audio from memory. Buffers still under way for the erased recording are dropped.
    func erase() {
        lock.withLock {
            ring.clear()
            converter.reset()
            utteranceStart = 0
            firstVoice = nil
            peekEnd = nil
            firstVoiceAfterPeek = nil
            _recording &+= 1
        }
    }

    /// Overwrites all buffered samples with zeros and resets utterance boundaries without changing `recording`,
    /// so an open `SpeechAudioSink` continues writing future utterances on the same stream.
    func clearSamples() {
        lock.withLock {
            ring.clear()
            converter.reset()
            utteranceStart = 0
            firstVoice = nil
            peekEnd = nil
            firstVoiceAfterPeek = nil
        }
    }

    /// Appends a captured buffer. `voicedFrameOffsets`: frame offsets (in the buffer's own rate) of
    /// the windows that sounded like speech. `recording`: the one it belongs to (nil: the current one).
    func record(_ buffer: AVAudioPCMBuffer, voicedFrameOffsets: [Int], recording: Int? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard recording == nil || recording == _recording else { return }
        _conversionsPerformed += 1
        guard let converted = converter.convert(buffer), let data = converted.floatChannelData else { return }
        let position = ring.totalWritten
        if let offset = voicedFrameOffsets.first {
            let scale = Double(Self.sampleRate) / buffer.format.sampleRate
            let voice = position + Int64((Double(offset) * scale).rounded())
            if firstVoice == nil { firstVoice = voice }
            if peekEnd != nil, firstVoiceAfterPeek == nil { firstVoiceAfterPeek = voice }
        }
        ring.append(UnsafeBufferPointer(start: data[0], count: Int(converted.frameLength)))
    }

    /// The audio of the utterance that just ended (nil if it is longer than the model's window or its
    /// start is no longer held); the next utterance starts here.
    func takeUtterance(preRollSeconds: Double = UtteranceAudioWindow.preRollSeconds) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        let audio = utteranceSoFar(preRollSeconds: preRollSeconds)
        begin(at: ring.totalWritten, firstVoice: nil)
        return audio
    }

    /// The audio of the current utterance up to now, without ending it (nil as in `takeUtterance`).
    func peekUtterance(preRollSeconds: Double = UtteranceAudioWindow.preRollSeconds) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        peekEnd = ring.totalWritten
        firstVoiceAfterPeek = nil
        return utteranceSoFar(preRollSeconds: preRollSeconds)
    }

    /// Extracts up to `maxSeconds` starting up to `preRollSeconds` before `firstVoice`, without changing
    /// the utterance start (used for standby wake-phrase prefix checks).
    func prefixSamples(preRollSeconds: Double, maxSeconds: Double) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        let end = ring.totalWritten
        guard end > utteranceStart else { return nil }
        let earliest = max(utteranceStart, ring.oldestAvailable)
        let preRoll = Int64((preRollSeconds * Double(Self.sampleRate)).rounded())
        let maxSamples = Int64((maxSeconds * Double(Self.sampleRate)).rounded(.down))
        let start: Int64
        if let firstVoice {
            start = max(earliest, firstVoice - preRoll)
        } else {
            start = max(earliest, end - maxSamples)
        }
        let cappedEnd = min(end, start + maxSamples)
        guard cappedEnd > start else { return nil }
        return ring.samples(in: start..<cappedEnd)
    }

    /// The utterance was what `peekUtterance` last returned: the next one starts where that stopped, so a voice
    /// that came in since belongs to it.
    func endUtteranceAtPeek() {
        lock.lock()
        defer { lock.unlock() }
        begin(at: peekEnd ?? ring.totalWritten, firstVoice: firstVoiceAfterPeek)
    }

    // Both: with `lock` held.
    private func utteranceSoFar(preRollSeconds: Double = UtteranceAudioWindow.preRollSeconds) -> [Float]? {
        let selection = UtteranceAudioWindow.select(utteranceStart: utteranceStart, firstVoice: firstVoice,
                                                    end: ring.totalWritten, oldestAvailable: ring.oldestAvailable,
                                                    sampleRate: Self.sampleRate, preRollSeconds: preRollSeconds)
        guard case .samples(let range) = selection else { return nil }
        return ring.samples(in: range)
    }

    private func begin(at position: Int64, firstVoice voice: Int64?) {
        utteranceStart = position
        firstVoice = voice
        peekEnd = nil
        firstVoiceAfterPeek = nil
    }

    /// Starts a new utterance at the current position (listening started).
    func restart() {
        lock.withLock { begin(at: ring.totalWritten, firstVoice: nil) }
    }
}
