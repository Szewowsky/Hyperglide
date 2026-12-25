import AVFoundation
import Foundation
import GlideCore

/// A microphone that is delivering audio to a `SpeechAudioSink`.
protocol OpenMicrophone: AnyObject, Sendable {
    /// False once it stopped itself (the input device or its sample rate changed).
    var isRunning: Bool { get }
    /// The object that posts `AVAudioEngineConfigurationChange`.
    var notificationSource: AnyObject { get }
    func close()
    /// Redirects this already-running microphone to `sink` without closing and reopening hardware.
    /// Returns true on success; implementations that do not support handoff return false.
    func replaceSink(_ sink: SpeechAudioSink) -> Bool
}

extension OpenMicrophone {
    func replaceSink(_ sink: SpeechAudioSink) -> Bool { false }
}

/// Thread-safe switch between an `AVAudioEngine` input tap and the currently active `SpeechAudioSink`.
/// Holding `lock` across `consume` guarantees that after `replaceSink(_:)` returns, the old sink
/// receives nothing more. For the first buffer delivered to the new sink, any frames whose `capturedAt`
/// host time precedes `replaceSink(_:)` are trimmed so pre-handoff audio does not enter the new sink.
final class AudioTapSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private let nowUptimeNs: @Sendable () -> UInt64
    private var sink: SpeechAudioSink?
    /// Host-time cutoff recorded at `replaceSink(_:)`: frames captured before this instant are trimmed
    /// from the new sink's first buffer(s) so audio recorded before key-down is never handed to push-to-talk.
    private var handoffCutoffNs: UInt64?

    init(
        sink: SpeechAudioSink,
        nowUptimeNs: @escaping @Sendable () -> UInt64 = { AudioTapSwitch.currentUptimeNanoseconds() }
    ) {
        self.sink = sink
        self.nowUptimeNs = nowUptimeNs
    }

    nonisolated static func currentUptimeNanoseconds() -> UInt64 {
        UInt64(AVAudioTime.seconds(forHostTime: mach_absolute_time()) * 1_000_000_000)
    }

    func consume(_ buffer: AVAudioPCMBuffer, capturedAt: UInt64?) {
        lock.lock()
        let current = sink
        let cutoff = handoffCutoffNs
        guard let current else {
            lock.unlock()
            return
        }
        var bufferToDeliver = buffer
        var timestampToDeliver = capturedAt
        if let cutoff, let capturedAt {
            if capturedAt >= cutoff {
                handoffCutoffNs = nil
            } else {
                let elapsedSeconds = Double(cutoff - capturedAt) / 1_000_000_000.0
                let sampleRate = buffer.format.sampleRate
                let skipFrames = sampleRate > 0 ? Int((elapsedSeconds * sampleRate).rounded(.down)) : 0
                let totalFrames = Int(buffer.frameLength)
                if skipFrames >= totalFrames {
                    lock.unlock()
                    return
                }
                if skipFrames > 0, let trimmed = Self.slice(buffer, startingAtFrame: skipFrames) {
                    bufferToDeliver = trimmed
                    timestampToDeliver = cutoff
                }
                handoffCutoffNs = nil
            }
        } else if cutoff != nil {
            handoffCutoffNs = nil
        }
        current.consume(bufferToDeliver, capturedAt: timestampToDeliver)
        lock.unlock()
    }

    func replaceSink(_ next: SpeechAudioSink) {
        let cutoff = nowUptimeNs()
        let previous = lock.withLock { () -> SpeechAudioSink? in
            handoffCutoffNs = cutoff
            defer { sink = next }
            return sink
        }
        previous?.close()
    }

    func clear() {
        let previous = lock.withLock { () -> SpeechAudioSink? in
            handoffCutoffNs = nil
            defer { sink = nil }
            return sink
        }
        previous?.close()
    }

    private static func slice(_ buffer: AVAudioPCMBuffer, startingAtFrame startFrame: Int) -> AVAudioPCMBuffer? {
        let remaining = Int(buffer.frameLength) - startFrame
        guard remaining > 0,
              let srcChannels = buffer.floatChannelData,
              let output = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(remaining)),
              let dstChannels = output.floatChannelData else { return nil }
        output.frameLength = AVAudioFrameCount(remaining)
        let channels = Int(buffer.format.channelCount)
        let stride = buffer.stride
        if buffer.format.isInterleaved {
            let src = srcChannels[0]
            let dst = dstChannels[0]
            dst.update(from: src.advanced(by: startFrame * channels), count: remaining * channels)
        } else if stride == 1 {
            for ch in 0..<channels {
                dstChannels[ch].update(from: srcChannels[ch].advanced(by: startFrame), count: remaining)
            }
        } else {
            for ch in 0..<channels {
                let src = srcChannels[ch]
                let dst = dstChannels[ch]
                for i in 0..<remaining {
                    dst[i * stride] = src[(startFrame + i) * stride]
                }
            }
        }
        return output
    }
}

final class EngineMicrophone: OpenMicrophone, @unchecked Sendable {
    private let engine: AVAudioEngine
    private let tapSwitch: AudioTapSwitch

    /// - Parameter stillWanted: Asked right before the microphone goes live; false throws `CancellationError`.
    init(uid: String, sink: SpeechAudioSink, requireExactDevice: Bool = false, stillWanted: () -> Bool) throws {
        let tapSwitch = AudioTapSwitch(sink: sink)
        self.tapSwitch = tapSwitch
        engine = try SpeechListener.openInput(
            uid: uid,
            sink: sink,
            tapSwitch: tapSwitch,
            requireExactDevice: requireExactDevice,
            stillWanted: stillWanted
        )
    }

    var isRunning: Bool { engine.isRunning }
    var notificationSource: AnyObject { engine }
    func close() {
        tapSwitch.clear()
        SpeechListener.closeInput(engine)
    }
    func replaceSink(_ sink: SpeechAudioSink) -> Bool {
        guard engine.isRunning else { return false }
        tapSwitch.replaceSink(sink)
        return true
    }
}

/// The microphone of a held shortcut. It opens off the main thread as soon as the key goes down, before it is
/// known whether the press is a tap or a hold, so the first words aren't lost. Whoever stops wanting it calls
/// `close()`: its audio is cut off at once, and the engine stops as soon as it can (or never starts).
final class HeldMicrophone: @unchecked Sendable {
    typealias Open = @Sendable (_ uid: String, _ sink: SpeechAudioSink,
                                _ stillWanted: @Sendable () -> Bool) throws -> any OpenMicrophone

    /// One at a time: a microphone is closed before the next one opens.
    static let queue = DispatchQueue(label: "app.hyperglide.microphone", qos: .userInteractive)

    let uid: String
    let sink: SpeechAudioSink
    private let lock = NSLock()
    // Guarded by `lock`.
    private var wanted = true
    private var result: Result<any OpenMicrophone, Error>?
    private var waiters: [CheckedContinuation<any OpenMicrophone, Error>] = []

    init(uid: String, sink: SpeechAudioSink, perf: PerfTrace, open: @escaping Open) {
        self.uid = uid
        self.sink = sink
        let start = perf.begin(.engineStart)
        let queued = perf.begin(.engineQueue)
        Self.queue.async {
            perf.end(queued)
            self.open(open)
            perf.end(start)
        }
    }

    /// Wraps an already-running microphone handed off from standby on the same input device.
    /// `opened()` resolves immediately without closing or reopening hardware.
    init(handedOff microphone: any OpenMicrophone, uid: String, sink: SpeechAudioSink) {
        self.uid = uid
        self.sink = sink
        self.result = .success(microphone)
    }

    /// The running microphone, once it is. The caller closes it from then on. Throws `CancellationError` after `close()`.
    func opened() async throws -> any OpenMicrophone {
        try await withCheckedThrowingContinuation { continuation in
            let known = lock.withLock { () -> Result<any OpenMicrophone, Error>? in
                guard wanted else { return .failure(CancellationError()) }
                if result == nil { waiters.append(continuation) }
                return result
            }
            if let known { continuation.resume(with: known) }
        }
    }

    /// Nothing is captured once this returns. The engine itself stops on `queue`.
    func close() {
        sink.close()
        let (opened, waiting) = lock.withLock { () -> (Result<any OpenMicrophone, Error>?, [CheckedContinuation<any OpenMicrophone, Error>]) in
            defer { wanted = false; result = nil; waiters = [] }
            return (result, waiters)
        }
        for waiter in waiting { waiter.resume(throwing: CancellationError()) }
        if case .success(let microphone)? = opened {
            Self.queue.async { microphone.close() }
        }
    }

    private func open(_ open: Open) {
        let isWanted: @Sendable () -> Bool = { self.lock.withLock { self.wanted } }
        guard isWanted() else { return }
        let result = Result { try open(uid, sink, isWanted) }
        let waiting = lock.withLock { () -> [CheckedContinuation<any OpenMicrophone, Error>]? in
            guard wanted else { return nil }
            self.result = result
            defer { waiters = [] }
            return waiters
        }
        if let waiting {
            for waiter in waiting { waiter.resume(with: result) }
        } else if case .success(let microphone) = result {
            microphone.close() // Released while the engine was starting.
        }
    }
}
