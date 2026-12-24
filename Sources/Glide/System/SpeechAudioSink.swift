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
        /// Goes up with every window that sounds like speech.
        var voicedWindows = 0
        var voicedSeconds: TimeInterval = 0
        /// Quiet audio since the last such window (infinite when there was none).
        var silence: TimeInterval = .infinity
        /// How far the loudest window since `forgetLoudest()` rose above the noise floor, on the 0...1 level scale.
        var loudest: Float = 0
    }

    /// Seconds between level updates.
    private static let levelInterval: TimeInterval = 0.05
    /// How far above the noise floor (on the 0...1 level scale, ~7.5 dB) counts as voice.
    private static let voiceMargin: Float = 0.15
    /// Per-window rate at which the noise floor creeps up toward louder steady noise.
    private static let noiseFloorRise: Float = 0.01

    private let levelHandler: @Sendable (Float) -> Void
    private let activityHandler: (@Sendable () -> Void)?
    private let recorder: UtteranceRecorder?
    /// The recording this sink belongs to; the recorder ignores it once that was erased.
    private let recording: Int?
    private let maxInitialNoiseFloor: Float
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
    /// Guards the meter: reads from the main actor never wait for a consumer.
    private let lock = NSLock()
    // Guarded by `lock`.
    private var smoothedLevel: Float = 0
    private var lastLevelDue: TimeInterval = 0
    private var noiseFloor: Float?
    private var lastVoiceTime: TimeInterval = -.infinity
    private var _activity = Activity()
    private var receivedAudio = false
    private var closed = false

    /// - Parameter maxInitialNoiseFloor: The highest level (0...1) the first window may set the noise floor to.
    ///   Someone already talking when the microphone opens would otherwise pass for the room's noise.
    /// - Parameter activityHandler: Called on the main queue after each buffer, once it is recorded.
    init(recorder: UtteranceRecorder?, maxInitialNoiseFloor: Float = 1, perf: PerfTrace = .shared,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         activityHandler: (@Sendable () -> Void)? = nil,
         levelHandler: @escaping @Sendable (Float) -> Void) {
        self.perf = perf
        self.capture = perf.capture
        self.now = now
        self.recorder = recorder
        self.recording = recorder?.recording
        self.maxInitialNoiseFloor = maxInitialNoiseFloor
        self.activityHandler = activityHandler
        self.levelHandler = levelHandler
    }

    var activity: Activity { lock.withLock { _activity } }
    func forgetLoudest() { lock.withLock { _activity.loudest = 0 } }

    /// Ignores every buffer from now on. Waits for a buffer already being handed on.
    func close() {
        // The replaced consumer is released after the lock, so nothing it holds is freed while the tap waits.
        _ = delivery.withLock { () -> Consumer? in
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
        // macOS usually delivers ~100 ms buffers; each is split into 50 ms windows whose levels
        // are spread out over time, so the meter moves at ~20 Hz instead of ~10 Hz.
        for (index, raw) in windows.enumerated() {
            // The floor follows quiet windows down at once and louder steady noise up slowly.
            let floor = noiseFloor.map { raw < $0 ? raw : $0 + (raw - $0) * Self.noiseFloorRise }
                ?? min(raw, maxInitialNoiseFloor)
            noiseFloor = floor
            _activity.loudest = max(_activity.loudest, raw - floor)
            let offset = index * windowFrames
            let seconds = Double(min(windowFrames, Int(buffer.frameLength) - offset)) / buffer.format.sampleRate
            if raw > floor + Self.voiceMargin {
                lastVoiceTime = now
                _activity.voicedWindows += 1
                _activity.voicedSeconds += seconds
                _activity.silence = 0
                voicedOffsets.append(offset)
            } else {
                _activity.silence += seconds
            }
            // Fast attack, slower release: the meter jumps with speech and settles gently.
            smoothedLevel += (raw - smoothedLevel) * (raw > smoothedLevel ? 0.6 : 0.25)
            let due = now + Double(index) * Self.levelInterval
            if due - lastLevelDue >= Self.levelInterval * 0.9 {
                lastLevelDue = due
                updates.append((due - now, smoothedLevel))
            }
        }
        lock.unlock()

        if isFirstBuffer {
            if let capturedAt { perf.mark(.audioFirstSample, in: capture, at: capturedAt) }
            perf.mark(.audioFirstBuffer, in: capture)
        }
        consumer?(buffer)
        recorder?.record(buffer, voicedFrameOffsets: voicedOffsets, recording: recording)
        delivery.unlock()
        if let activityHandler { DispatchQueue.main.async(execute: activityHandler) }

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

    private static func windowFrames(for format: AVAudioFormat) -> Int {
        max(1, Int(format.sampleRate * levelInterval))
    }

    /// An interface can carry the microphone on a channel other than the first.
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
            for channel in 0..<count {
                let samples = channels[channel]
                var power: Float = 0
                for i in start..<end {
                    let sample = samples[i * stride]
                    power += sample * sample
                }
                peakPower = max(peakPower, power)
            }
            levels.append(normalizedLevel(rms: (peakPower / Float(end - start)).squareRoot()))
            start = end
        }
        return levels
    }

    /// Maps RMS amplitude onto a -50...0 dBFS scale, which follows perceived loudness: room
    /// noise sits near 0 and normal speech lands around the middle.
    private static func normalizedLevel(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        return min(1, max(0, (20 * log10(rms) + 50) / 50))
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

    /// Identifies what is being recorded now; `erase` changes it.
    var recording: Int { lock.withLock { _recording } }
    var isErased: Bool { lock.withLock { ring.totalWritten == 0 } }
    /// Length of the current utterance so far.
    var utteranceSeconds: Double {
        lock.withLock { Double(ring.totalWritten - utteranceStart) / Double(Self.sampleRate) }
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

    /// Appends a captured buffer. `voicedFrameOffsets`: frame offsets (in the buffer's own rate) of
    /// the windows that sounded like speech. `recording`: the one it belongs to (nil: the current one).
    func record(_ buffer: AVAudioPCMBuffer, voicedFrameOffsets: [Int], recording: Int? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard recording == nil || recording == _recording else { return }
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
    func takeUtterance() -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        let audio = utteranceSoFar()
        begin(at: ring.totalWritten, firstVoice: nil)
        return audio
    }

    /// The audio of the current utterance up to now, without ending it (nil as in `takeUtterance`).
    func peekUtterance() -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        peekEnd = ring.totalWritten
        firstVoiceAfterPeek = nil
        return utteranceSoFar()
    }

    /// The utterance was what `peekUtterance` last returned: the next one starts where that stopped, so a voice
    /// that came in since belongs to it.
    func endUtteranceAtPeek() {
        lock.lock()
        defer { lock.unlock() }
        begin(at: peekEnd ?? ring.totalWritten, firstVoice: firstVoiceAfterPeek)
    }

    // Both: with `lock` held.
    private func utteranceSoFar() -> [Float]? {
        let selection = UtteranceAudioWindow.select(utteranceStart: utteranceStart, firstVoice: firstVoice,
                                                    end: ring.totalWritten, oldestAvailable: ring.oldestAvailable,
                                                    sampleRate: Self.sampleRate)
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
