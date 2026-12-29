import AppKit
import Combine
import CoreImage
import CoreMedia
import CoreVideo
import GlideCore
import ImageIO
import ScreenCaptureKit

@MainActor
protocol PerceptionStreamHandle: AnyObject {
    func stopCapture() async throws
}

extension SCStream: PerceptionStreamHandle {}

@MainActor
protocol PerceptionScreenCaptureBackend: AnyObject {
    func invalidateDisplays()
    func startStream(key: PerceptionScreenCapture.StreamKey,
                     frames: PerceptionFrameStore,
                     generation: UInt64,
                     sampleQueue: DispatchQueue,
                     onStop: @escaping @Sendable (UInt64) -> Void) async -> (any PerceptionStreamHandle)?
    func captureOnce(key: PerceptionScreenCapture.StreamKey,
                     crop: CGRect?,
                     encoder: PerceptionJPEGEncoder,
                     perfSlot: PerfTrace.Slot) async -> Data?
    /// For a task from an agent. `isAllowed` is asked again after every wait: a step that isn't allowed any more doesn't begin.
    func captureOnce(key: PerceptionScreenCapture.StreamKey, crop: CGRect?, encoder: PerceptionJPEGEncoder, perfSlot: PerfTrace.Slot,
                     isAllowed: @MainActor () -> Bool) async -> Data?
}

extension PerceptionScreenCaptureBackend {
    func captureOnce(key: PerceptionScreenCapture.StreamKey, crop: CGRect?, encoder: PerceptionJPEGEncoder, perfSlot: PerfTrace.Slot,
                     isAllowed: @MainActor () -> Bool) async -> Data? {
        guard isAllowed() else { return nil }
        return await captureOnce(key: key, crop: crop, encoder: encoder, perfSlot: perfSlot)
    }
}

/// Screenshots for observations.
///
/// While enabled, a low-rate ScreenCaptureKit stream of the target display keeps the newest
/// frame at hand, so a screenshot is usually just "encode the latest frame". When no frame
/// newer than the request exists within one frame interval, a one-shot capture is used
/// instead. Glide's own windows (panel, overlay) are excluded from every capture. The
/// stream is stopped when the task finishes (or after `idleTimeout` when the opt-in
/// `keepScreenStreamWarm` flag is enabled) and restarted on demand.
///
/// What a picture may show comes from `ScreenshotRules`, asked before every picture. One taken under rules that changed meanwhile
/// is thrown away, wherever it got to.
///
/// Callers must check Screen Recording permission first; this type never prompts.
@MainActor
final class PerceptionScreenCapture {
    struct StreamKey: Equatable {
        var displayID: CGDirectDisplayID
        var width: Int
        var height: Int
        /// What it may show, and the version of the rules that said so. Other rules make it another stream.
        var scope = PictureScope.everythingButHyperglide
        var rulesVersion: UInt64 = 0
        /// The display's size in points, for a picture of listed apps only: without an explicit area macOS starts such a picture at
        /// the corner of a window, not of the display, and every click would be off.
        var area: CGSize?
    }

    typealias Sleep = @MainActor (Duration) async throws -> Void

    private static let framesPerSecond: Int32 = 5
    private static let frameIntervalNanos: UInt64 = 1_000_000_000 / UInt64(framesPerSecond)
    /// How long past one frame interval to wait for a frame newer than the request.
    private static let freshnessSlackNanos: UInt64 = 60_000_000
    static let idleTimeout: Duration = .seconds(120)
    private static let restartBackoff: TimeInterval = 3

    private(set) static var instanceCount = 0

    /// nil: pictures of the whole screen, whatever the switches say. Only with a made-up system: the real one needs rules.
    let rules: ScreenshotRules?
    private var rulesSubscription: AnyCancellable?
    private let backend: any PerceptionScreenCaptureBackend
    private let sleep: Sleep
    private let keepWarmDuringIdle: @MainActor () -> Bool
    private let frames = PerceptionFrameStore()
    private let encoder: PerceptionJPEGEncoder
    private let sampleQueue = DispatchQueue(label: "app.hyperglide.perception.frames", qos: .userInitiated)

    private(set) var isEnabled = false
    var isStreamActive: Bool { stream != nil }
    private var stream: (any PerceptionStreamHandle)?
    private var streamKey: StreamKey?
    /// The stream configuration being started or running; nil when none is wanted.
    private var requestedKey: StreamKey?
    private var generation: UInt64 = 0
    /// Serializes stream start/stop so they never interleave across suspension points.
    private var lifecycleTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var lastFailure: (key: StreamKey, uptime: TimeInterval)?

    convenience init(rules: ScreenshotRules) {
        self.init(backend: LivePerceptionScreenCaptureBackend(), rules: rules)
    }

    /// - Parameters:
    ///   - keepWarmDuringIdle: Keeping `SCStream` open during `.idle` keeps macOS's screen
    ///     capture session (and menu bar indicator) alive for `idleTimeout`, so it stays
    ///     off unless opted into (`defaults write app.hyperglide.mac keepScreenStreamWarm -bool YES`).
    init(backend: any PerceptionScreenCaptureBackend, rules: ScreenshotRules? = nil, encoder: PerceptionJPEGEncoder = PerceptionJPEGEncoder(),
         sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
         keepWarmDuringIdle: @escaping @MainActor () -> Bool = { UserDefaults.standard.bool(forKey: "keepScreenStreamWarm") }) {
        Self.instanceCount += 1
        self.backend = backend
        self.rules = rules
        self.encoder = encoder
        self.sleep = sleep
        self.keepWarmDuringIdle = keepWarmDuringIdle
        rulesSubscription = rules?.changes.sink { [weak self] in self?.dropStreamOfOtherRules() }
    }

    func waitForLifecycle() async {
        await lifecycleTask?.value
    }

    func waitForIdleAndLifecycle() async {
        await idleTask?.value
        await lifecycleTask?.value
    }

    func recordTestFrame(_ pixelBuffer: CVPixelBuffer) {
        frames.record(generation: generation, status: .complete, pixelBuffer: pixelBuffer)
    }

    /// Open a stream only on an actual screenshot request during a task. A note uses one shot.
    func updateStreaming(phase: AgentPhase, policy: ScreenshotPolicy) {
        if policy == .never || phase == .paused {
            stop()
            return
        }
        switch phase {
        case .starting, .thinking, .acting:
            isEnabled = true
            idleTask?.cancel()
            idleTask = nil
        case .confirming:
            if keepWarmDuringIdle() {
                isEnabled = true
                idleTask?.cancel()
                idleTask = nil
            } else {
                stop()
            }
        case .idle, .error, .paused:
            if keepWarmDuringIdle(), phase != .paused {
                if requestedKey != nil || stream != nil {
                    scheduleIdleStop()
                }
            } else {
                stop()
            }
        }
    }

    func stop() {
        isEnabled = false
        requestedKey = nil
        idleTask?.cancel()
        idleTask = nil
        enqueueLifecycle { await $0.tearDownStream() }
    }

    /// Display configuration changed: shareable content (display list) must be fetched again.
    func invalidateDisplays() {
        backend.invalidateDisplays()
    }

    /// A JPEG of `displayID` at exactly `canvas.size`, reflecting the screen no earlier than
    /// `notBefore` (a `DispatchTime` uptime in nanoseconds). Nil if capture fails.
    /// - Parameter crop: The part of the picture to keep, in `canvas` pixels (top-left origin), for a canvas
    ///   cropped to the front window (`WindowCrop`). The stream keeps capturing the whole display either way.
    /// - Parameter startStreamIfNeeded: False for one-off captures (such as notes) that should reuse an
    ///   already warm matching stream and share display/encoder caches without launching a new stream.
    /// - Parameter encoder: Another one than the model's pictures get, with a `taskPicture` only.
    /// - Parameter isStillAllowed: What else has to hold with a `taskPicture`, up to the moment of the shot.
    /// - Parameter perfSlot: Whose interaction the encoding time counts for.
    func jpeg(displayID: CGDirectDisplayID, canvas: Canvas, crop: CGRect? = nil, notBefore: UInt64,
              startStreamIfNeeded: Bool = true, perfSlot: PerfTrace.Slot = .agent,
              taskPicture: TaskPicture? = nil, encoder: PerceptionJPEGEncoder? = nil,
              isStillAllowed: @MainActor () -> Bool = { true }) async -> Data? {
        // A task needs the current list from macOS on EVERY shot, even with a warm stream of the same display.
        if let taskPicture {
            guard case let .visible(pid, scope, version) = taskPicture, pid > 0,
                  case let .only(apps) = scope, apps.count == 1, let rules, rules.taskVersion == version,
                  !Task.isCancelled else { return nil }
            let key = key(displayID: displayID, canvas: canvas, scope: scope)
            let data = await backend.captureOnce(key: key, crop: crop, encoder: encoder ?? self.encoder, perfSlot: perfSlot) {
                rules.taskVersion == version && isStillAllowed() && !Task.isCancelled
            }
            return rules.taskVersion == version && !Task.isCancelled ? data : nil
        }
        let key = key(displayID: displayID, canvas: canvas)
        dropStreamOfOtherRules()
        guard key.scope != .nothing else { return nil }
        if isEnabled && startStreamIfNeeded {
            ensureStream(key)
            scheduleIdleStop()
        } else if streamKey == key, stream != nil, idleTask != nil {
            scheduleIdleStop()
        }
        if streamKey == key, stream != nil {
            let deadline = notBefore + Self.frameIntervalNanos + Self.freshnessSlackNanos
            if let frame = await frames.freshFrame(notBefore: notBefore, deadline: deadline, generation: generation) {
                let encoder = self.encoder
                let size = canvas.size
                let data = await Task.detached(priority: .userInitiated) {
                    let encode = PerfTrace.begin(.jpegEncode, slot: perfSlot)
                    defer { PerfTrace.end(encode) }
                    return encoder.jpeg(from: frame.buffer, size: size, crop: crop)
                }.value
                if let data { return isCurrent(key) ? data : nil }
            }
        }
        guard !Task.isCancelled, isCurrent(key) else { return nil }
        let data = await backend.captureOnce(key: key, crop: crop, encoder: self.encoder, perfSlot: perfSlot)
        return isCurrent(key) ? data : nil
    }

    /// No switch changed since `key` was made.
    private func isCurrent(_ key: StreamKey) -> Bool { key.rulesVersion == rules?.version ?? 0 }

    /// Ends a stream, running or still starting, that shows something else than a picture may show now. Its frames go at once.
    private func dropStreamOfOtherRules() {
        guard let rules, let key = requestedKey ?? streamKey,
              !isCurrent(key) || key.scope != rules.scope else { return }
        requestedKey = nil
        frames.invalidate(generation: generation)
        enqueueLifecycle { await $0.tearDownStream() }
    }

    /// The steps of one picture: what it may show, the shot, the JPEG. After a loss meanwhile the next one doesn't begin.
    static func shoot<Filter>(isAllowed: @MainActor () -> Bool, filter: @MainActor () async -> Filter?,
                              capture: @MainActor (Filter) async throws -> CGImage, encode: @MainActor (CGImage) async -> Data?) async -> Data? {
        guard let filter = await filter(), isAllowed() else { return nil }
        guard let image = try? await capture(filter), isAllowed() else { return nil }
        return await encode(image)
    }

    // MARK: - Stream lifecycle

    private func ensureStream(_ key: StreamKey) {
        guard isEnabled, requestedKey != key else { return }
        if let lastFailure, lastFailure.key == key,
           ProcessInfo.processInfo.systemUptime - lastFailure.uptime < Self.restartBackoff {
            return
        }
        requestedKey = key
        enqueueLifecycle { await $0.startStream(key) }
    }

    private func enqueueLifecycle(_ operation: @escaping @MainActor (PerceptionScreenCapture) async -> Void) {
        let previous = lifecycleTask
        lifecycleTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await operation(self)
        }
    }

    private func startStream(_ key: StreamKey) async {
        // Superseded by a newer request, or stopped, while queued.
        guard isEnabled, requestedKey == key else { return }
        if streamKey == key, stream != nil { return }
        await tearDownStream()
        guard isEnabled, requestedKey == key else { return }

        generation &+= 1
        let generation = self.generation
        frames.begin(generation: generation)
        guard let newStream = await backend.startStream(
            key: key, frames: frames, generation: generation, sampleQueue: sampleQueue,
            onStop: { [weak self] stoppedGeneration in
                Task { @MainActor [weak self] in self?.streamDidStop(generation: stoppedGeneration) }
            }
        ) else {
            frames.invalidate(generation: generation)
            recordFailure(key)
            return
        }
        stream = newStream
        streamKey = key
        lastFailure = nil
        // stop() ran while starting. (A newer request is already queued behind us and will replace it.)
        if !isEnabled { await tearDownStream() }
    }

    private func recordFailure(_ key: StreamKey) {
        lastFailure = (key, ProcessInfo.processInfo.systemUptime)
        if requestedKey == key { requestedKey = nil }
    }

    private func tearDownStream() async {
        guard let stream else { return }
        self.stream = nil
        streamKey = nil
        frames.invalidate(generation: generation)
        // Throws if the stream already stopped on its own; either way it is gone.
        try? await stream.stopCapture()
    }

    /// The stream stopped with an error (display gone, permission revoked, …). It is restarted
    /// lazily by the next request.
    private func streamDidStop(generation stoppedGeneration: UInt64) {
        guard stoppedGeneration == generation, stream != nil else { return }
        // Back off before restarting the same configuration, in case the cause persists.
        if let streamKey { lastFailure = (streamKey, ProcessInfo.processInfo.systemUptime) }
        stream = nil
        streamKey = nil
        requestedKey = nil
        frames.invalidate(generation: stoppedGeneration)
    }

    private func scheduleIdleStop() {
        idleTask?.cancel()
        let sleep = self.sleep
        idleTask = Task { [weak self] in
            try? await sleep(Self.idleTimeout)
            guard !Task.isCancelled, let self else { return }
            self.idleTask = nil
            self.isEnabled = false
            self.requestedKey = nil
            self.enqueueLifecycle { await $0.tearDownStream() }
        }
    }

    private func key(displayID: CGDirectDisplayID, canvas: Canvas, scope: PictureScope? = nil) -> StreamKey {
        var key = StreamKey(displayID: displayID,
                            width: max(1, Int(canvas.size.width.rounded())),
                            height: max(1, Int(canvas.size.height.rounded())))
        if let rules {
            key.scope = scope ?? rules.scope
            key.rulesVersion = rules.version
        }
        if case .only = key.scope { key.area = canvas.displayFrame.size }
        return key
    }

    static func configuration(for key: StreamKey, streaming: Bool) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        // ScreenCaptureKit scales to the canvas size on the GPU.
        configuration.width = key.width
        configuration.height = key.height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = true
        configuration.capturesAudio = false
        if let area = key.area { configuration.sourceRect = CGRect(origin: .zero, size: area) }
        if streaming {
            configuration.queueDepth = 3
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
        }
        return configuration
    }
}

@MainActor
private final class LivePerceptionScreenCaptureBackend: PerceptionScreenCaptureBackend {
    private struct CaptureTarget {
        var display: SCDisplay
        var excludedApps: [SCRunningApplication]
    }

    private final class StreamBox: PerceptionStreamHandle {
        private let stream: SCStream
        private let output: PerceptionStreamOutput

        init(stream: SCStream, output: PerceptionStreamOutput) {
            self.stream = stream
            self.output = output
        }

        func stopCapture() async throws {
            defer { withExtendedLifetime(output) {} }
            try await stream.stopCapture()
        }
    }

    /// Minimum spacing of shareable-content refreshes while Glide's own app isn't listed yet.
    private static let contentRefreshInterval: TimeInterval = 2

    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private var content: SCShareableContent?
    private var ownApp: SCRunningApplication?
    private var contentUptime: TimeInterval = 0
    private var contentTask: Task<SCShareableContent?, Never>?

    func invalidateDisplays() {
        content = nil
    }

    func startStream(key: PerceptionScreenCapture.StreamKey,
                     frames: PerceptionFrameStore,
                     generation: UInt64,
                     sampleQueue: DispatchQueue,
                     onStop: @escaping @Sendable (UInt64) -> Void) async -> (any PerceptionStreamHandle)? {
        guard let filter = await filter(for: key) else { return nil }
        let output = PerceptionStreamOutput(store: frames, generation: generation, onStop: onStop)
        let newStream = SCStream(filter: filter,
                                 configuration: PerceptionScreenCapture.configuration(for: key, streaming: true),
                                 delegate: output)
        do {
            try newStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
            try await newStream.startCapture()
        } catch {
            return nil
        }
        return StreamBox(stream: newStream, output: output)
    }

    func captureOnce(key: PerceptionScreenCapture.StreamKey,
                     crop: CGRect?,
                     encoder: PerceptionJPEGEncoder,
                     perfSlot: PerfTrace.Slot) async -> Data? {
        await captureOnce(key: key, crop: crop, encoder: encoder, perfSlot: perfSlot, isAllowed: { true })
    }

    func captureOnce(key: PerceptionScreenCapture.StreamKey, crop: CGRect?, encoder: PerceptionJPEGEncoder, perfSlot: PerfTrace.Slot,
                     isAllowed: @MainActor () -> Bool) async -> Data? {
        await PerceptionScreenCapture.shoot(isAllowed: isAllowed, filter: { await filter(for: key) }, capture: { filter in
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: PerceptionScreenCapture.configuration(for: key, streaming: false))
        }, encode: { image in
            let image = PerceptionImageBox(image: image)
            return await Task.detached(priority: .userInitiated) {
                let encode = PerfTrace.begin(.jpegEncode, slot: perfSlot)
                defer { PerfTrace.end(encode) }
                return encoder.jpeg(from: image.image, crop: crop)
            }.value
        })
    }

    /// The one place where a decision becomes a filter. nil: no picture.
    private func filter(for key: PerceptionScreenCapture.StreamKey) async -> SCContentFilter? {
        switch key.scope {
        case .everythingButHyperglide:
            guard let target = await captureTarget(for: key.displayID) else { return nil }
            return SCContentFilter(display: target.display, excludingApplications: target.excludedApps, exceptingWindows: [])
        case .only:
            // Read now, never from the cache: an app that started since then would be missing.
            guard let content = await refreshContent(),
                  let display = content.displays.first(where: { $0.displayID == key.displayID }),
                  let apps = key.scope.picked(from: content.applications, processID: \.processID, bundleID: \.bundleIdentifier) else { return nil }
            return SCContentFilter(display: display, including: apps, exceptingWindows: [])
        case .nothing:
            return nil
        }
    }

    private func captureTarget(for displayID: CGDirectDisplayID) async -> CaptureTarget? {
        let now = ProcessInfo.processInfo.systemUptime
        let missingSelf = ownApp == nil && now - contentUptime >= Self.contentRefreshInterval
        if let target = cachedTarget(for: displayID), !missingSelf { return target }
        await refreshContent()
        return cachedTarget(for: displayID)
    }

    private func cachedTarget(for displayID: CGDirectDisplayID) -> CaptureTarget? {
        guard let display = content?.displays.first(where: { $0.displayID == displayID }) else { return nil }
        return CaptureTarget(display: display, excludedApps: ownApp.map { [$0] } ?? [])
    }

    /// Fetches the display and app lists; concurrent callers share one request. nil when macOS didn't answer.
    @discardableResult
    private func refreshContent() async -> SCShareableContent? {
        if let pending = contentTask { return await pending.value }
        let task = Task { [weak self] in
            let fresh = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            self?.applyContent(fresh)
            return fresh
        }
        contentTask = task
        let fresh = await task.value
        contentTask = nil
        return fresh
    }

    private func applyContent(_ fresh: SCShareableContent?) {
        contentUptime = ProcessInfo.processInfo.systemUptime
        guard let fresh else { return }
        content = fresh
        if let me = fresh.applications.first(where: { $0.processID == ownPID }) {
            ownApp = me
        }
    }
}

// MARK: - Frame store

/// Sendable wrapper for handing a frame to a background encoding task.
struct PerceptionPixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

/// Sendable wrapper for an immutable captured image.
private struct PerceptionImageBox: @unchecked Sendable {
    let image: CGImage
}

/// The newest stream frame, plus "a stream callback arrived" signalling for freshness waits.
/// Written on the sample queue, read from the main actor; all state is guarded by `lock`.
final class PerceptionFrameStore: @unchecked Sendable {
    private let lock = NSLock()
    /// The stream whose frames are accepted; 0 = none.
    private var generation: UInt64 = 0
    private var frame: CVPixelBuffer?
    /// Uptime (ns) of the newest callback that proves `frame` is current (a new frame or an idle tick).
    private var confirmedAt: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    private var nextWaiterID: UInt64 = 0

    /// A new stream is starting: drop the old frame and accept only this stream's callbacks.
    func begin(generation: UInt64) {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            self.generation = generation
            frame = nil
            confirmedAt = 0
            return takeWaiters()
        }
        pending.forEach { $0.resume() }
    }

    /// The stream ended: release its frame (and its IOSurface) right away.
    func invalidate(generation: UInt64) {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard self.generation == generation else { return [] }
            self.generation = 0
            frame = nil
            confirmedAt = 0
            return takeWaiters()
        }
        pending.forEach { $0.resume() }
    }

    func record(generation: UInt64, status: SCFrameStatus, pixelBuffer: CVPixelBuffer?) {
        let now = DispatchTime.now().uptimeNanoseconds
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard generation == self.generation, generation != 0 else { return [] }
            switch status {
            case .complete:
                guard let pixelBuffer else { return [] }
                frame = pixelBuffer
            case .idle:
                // Nothing changed since the previous frame, so it is still accurate.
                guard frame != nil else { return [] }
            default:
                // Blank, suspended, started, stopped: no trustworthy picture.
                return []
            }
            confirmedAt = now
            return takeWaiters()
        }
        pending.forEach { $0.resume() }
    }

    /// The newest frame of `generation` if a callback after `notBefore` vouches for it, waiting
    /// for the next callback until `deadline` if necessary.
    func freshFrame(notBefore: UInt64, deadline: UInt64, generation: UInt64) async -> PerceptionPixelBufferBox? {
        while true {
            let (current, alive) = lock.withLock { () -> (CVPixelBuffer?, Bool) in
                let alive = self.generation == generation && generation != 0
                return (alive && confirmedAt >= notBefore ? frame : nil, alive)
            }
            if let current { return PerceptionPixelBufferBox(buffer: current) }
            let now = DispatchTime.now().uptimeNanoseconds
            guard alive, now < deadline, !Task.isCancelled else { return nil }
            await waitForCallback(notBefore: notBefore, generation: generation, timeoutNanos: deadline - now)
        }
    }

    /// Suspends until the next stream callback, the timeout, or cancellation.
    private func waitForCallback(notBefore: UInt64, generation: UInt64, timeoutNanos: UInt64) async {
        let id = lock.withLock { () -> UInt64 in
            nextWaiterID &+= 1
            return nextWaiterID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    // Re-check under the lock: a callback (or a stream change) may have landed since
                    // the caller looked, and a cancellation handler that already ran found nothing to resume.
                    if Task.isCancelled || confirmedAt >= notBefore || self.generation != generation { return true }
                    waiters[id] = continuation
                    return false
                }
                if resumeNow {
                    continuation.resume()
                    return
                }
                let delay = DispatchTimeInterval.nanoseconds(Int(min(timeoutNanos, UInt64(Int.max))))
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.resumeWaiter(id)
                }
            }
        } onCancel: {
            self.resumeWaiter(id)
        }
    }

    private func resumeWaiter(_ id: UInt64) {
        let continuation = lock.withLock { waiters.removeValue(forKey: id) }
        continuation?.resume()
    }

    /// Call with `lock` held.
    private func takeWaiters() -> [CheckedContinuation<Void, Never>] {
        guard !waiters.isEmpty else { return [] }
        let pending = Array(waiters.values)
        waiters.removeAll()
        return pending
    }
}

// MARK: - Stream output

/// Receives stream callbacks on the sample queue and forwards frames to the store.
private final class PerceptionStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let store: PerceptionFrameStore
    private let generation: UInt64
    private let onStop: @Sendable (UInt64) -> Void

    init(store: PerceptionFrameStore, generation: UInt64, onStop: @escaping @Sendable (UInt64) -> Void) {
        self.store = store
        self.generation = generation
        self.onStop = onStop
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }
        let pixelBuffer = status == .complete ? CMSampleBufferGetImageBuffer(sampleBuffer) : nil
        store.record(generation: generation, status: status, pixelBuffer: pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop(generation)
    }
}

// MARK: - JPEG encoding

/// Converts frames to JPEG with one shared CIContext. Thread-safe; used from background tasks.
class PerceptionJPEGEncoder: @unchecked Sendable {
    static let defaultQuality: CGFloat = 0.55

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private let quality: CGFloat

    init(quality: CGFloat = PerceptionJPEGEncoder.defaultQuality) {
        self.quality = quality
    }

    /// Renders a BGRA frame at exactly `size` pixels (scaling if the frame differs) and encodes it, or only
    /// the `crop` part of that picture (in its pixels, top-left origin) when given.
    func jpeg(from pixelBuffer: CVPixelBuffer, size: CGSize, crop: CGRect? = nil) -> Data? {
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = image.extent
        guard extent.width >= 1, extent.height >= 1, size.width >= 1, size.height >= 1 else { return nil }
        if abs(extent.width - size.width) > 0.5 || abs(extent.height - size.height) > 0.5 {
            image = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                .concatenating(CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height)))
        }
        var region = CGRect(origin: .zero, size: size)
        if let crop {
            // A picture that doesn't match the cropped canvas would put every coordinate off: none instead.
            guard let cropped = Self.ciRegion(crop: crop, in: size) else { return nil }
            region = cropped
        }
        guard let cgImage = context.createCGImage(image, from: region, format: .RGBA8,
                                                  colorSpace: colorSpace, deferred: false) else { return nil }
        return jpeg(from: cgImage)
    }

    /// `crop` (top-left origin) as a Core Image rectangle (bottom-left origin) of a picture of `size`, or nil
    /// when it is not a whole-pixel rectangle inside the picture.
    static func ciRegion(crop: CGRect, in size: CGSize) -> CGRect? {
        let inside = CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5).contains(crop)
        guard inside, crop.width >= 1, crop.height >= 1 else { return nil }
        return CGRect(x: crop.minX, y: size.height - crop.maxY, width: crop.width, height: crop.height)
    }

    /// Encodes `image`, or only its `crop` part (in its pixels, top-left origin) when given.
    func jpeg(from image: CGImage, crop: CGRect?) -> Data? {
        guard let crop else { return jpeg(from: image) }
        let size = CGSize(width: image.width, height: image.height)
        guard Self.ciRegion(crop: crop, in: size) != nil, let part = image.cropping(to: crop) else { return nil }
        return jpeg(from: part)
    }

    func jpeg(from image: CGImage) -> Data? { jpeg(from: image, quality: quality) }

    func jpeg(from image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
