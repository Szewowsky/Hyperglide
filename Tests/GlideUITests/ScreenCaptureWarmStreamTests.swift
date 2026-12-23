import CoreGraphics
import CoreVideo
import Foundation
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

@MainActor
final class ScreenCaptureWarmStreamTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "app.glide.tests.capture-\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testWarmStreamLivesAfterTaskAndStopsAfter120SecondsWithSubstitutedClock() async throws {
        let clock = CaptureTestClock()
        let backend = FakeScreenCaptureBackend()
        let capture = PerceptionScreenCapture(
            backend: backend,
            sleep: { try await clock.sleep(for: $0) },
            keepWarmDuringIdle: { true }
        )
        let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))

        capture.updateStreaming(phase: .starting, policy: .auto)
        backend.nextOneShot = Data([1, 2, 3])
        _ = await capture.jpeg(displayID: 1, canvas: canvas, notBefore: 0)
        await capture.waitForLifecycle()

        XCTAssertEqual(backend.startCount, 1)
        XCTAssertEqual(backend.stopCount, 0)
        XCTAssertTrue(capture.isStreamActive)

        // Task ends -> warm stream stays alive when the opt-in flag is enabled.
        capture.updateStreaming(phase: .idle, policy: .auto)
        await clock.waitUntilWaiting()
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.stopCount, 0)
        XCTAssertTrue(capture.isStreamActive)

        // Still alive at 119 s.
        await clock.advance(by: .seconds(119))
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.stopCount, 0)
        XCTAssertTrue(capture.isStreamActive)

        // A frame delivered by the warm stream is reused and resets the 120 s idle deadline.
        backend.captureOnceCount = 0
        capture.updateStreaming(phase: .thinking, policy: .auto)
        capture.recordTestFrame(makePixelBuffer())
        let warmData = await capture.jpeg(displayID: 1, canvas: canvas, notBefore: 0)
        XCTAssertNotNil(warmData)
        XCTAssertEqual(backend.captureOnceCount, 0)

        capture.updateStreaming(phase: .idle, policy: .auto)
        await clock.waitUntilWaiting()
        await clock.advance(by: .seconds(119))
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.stopCount, 0)
        XCTAssertTrue(capture.isStreamActive)

        // Reaches 120 s -> stream tears down.
        await clock.advance(by: .seconds(1))
        await capture.waitForIdleAndLifecycle()
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(capture.isStreamActive)
    }

    func testPolicyNeverPrivacyPauseAndStopEndStreamImmediately() async throws {
        let clock = CaptureTestClock()
        let backend = FakeScreenCaptureBackend()
        let capture = PerceptionScreenCapture(
            backend: backend,
            sleep: { try await clock.sleep(for: $0) },
            keepWarmDuringIdle: { true }
        )
        let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        backend.nextOneShot = Data([1, 2, 3])

        // 1. Policy .never stops immediately.
        capture.updateStreaming(phase: .starting, policy: .auto)
        _ = await capture.jpeg(displayID: 1, canvas: canvas, notBefore: 0)
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)
        capture.updateStreaming(phase: .idle, policy: .never)
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(capture.isStreamActive)

        // 2. Privacy pause (.paused) stops immediately.
        capture.updateStreaming(phase: .acting, policy: .auto)
        _ = await capture.jpeg(displayID: 1, canvas: canvas, notBefore: 0)
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)
        capture.updateStreaming(phase: .paused, policy: .auto)
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.stopCount, 2)
        XCTAssertFalse(capture.isStreamActive)

        // 3. Shutdown stop() stops immediately.
        capture.updateStreaming(phase: .starting, policy: .auto)
        _ = await capture.jpeg(displayID: 1, canvas: canvas, notBefore: 0)
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)
        capture.stop()
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.stopCount, 3)
        XCTAssertFalse(capture.isStreamActive)
    }

    func testDefaultPrivacyFlagStopsStreamImmediatelyOnIdle() async throws {
        let clock = CaptureTestClock()
        let backend = FakeScreenCaptureBackend()
        let capture = PerceptionScreenCapture(
            backend: backend,
            sleep: { try await clock.sleep(for: $0) }
        )
        let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        backend.nextOneShot = Data([1, 2, 3])

        capture.updateStreaming(phase: .starting, policy: .auto)
        _ = await capture.jpeg(displayID: 1, canvas: canvas, notBefore: 0)
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)

        capture.updateStreaming(phase: .idle, policy: .auto)
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(capture.isStreamActive)
    }

    func testNoteCaptureUsesSharedScreenCaptureWithoutCreatingNewInstance() async throws {
        let settings = AppSettings(defaults: defaults)
        settings.screenshotPolicy = .auto
        let backend = FakeScreenCaptureBackend()
        backend.nextOneShot = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let sharedCapture = PerceptionScreenCapture(backend: backend)
        let engine = PerceptionEngine(settings: settings, capture: sharedCapture)
        XCTAssertTrue(engine.capture === sharedCapture)

        let target = (id: CGDirectDisplayID(42), canvas: Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                                                size: CGSize(width: 1920, height: 1080)))
        let baseline = PerceptionScreenCapture.instanceCount
        let first = try await NoteCapture.read(.screen, settings: settings, screenCapture: sharedCapture,
                                               hasScreenPermission: { true }, screenTarget: { target })
        let second = try await NoteCapture.read(.screen, settings: settings, screenCapture: sharedCapture,
                                                hasScreenPermission: { true }, screenTarget: { target })
        XCTAssertEqual(first.jpeg, Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(second.jpeg, Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(PerceptionScreenCapture.instanceCount, baseline, "NoteCapture must not allocate a new PerceptionScreenCapture")
        XCTAssertEqual(backend.captureOnceCount, 2)
        XCTAssertEqual(backend.startCount, 0, "one-shot note capture while idle must not start an SCStream")
    }

    private func makePixelBuffer() -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, 1280, 800, kCVPixelFormatType_32BGRA, attributes, &buffer)
        return buffer!
    }
}

private final class CaptureTestClock: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var now: Duration = .zero
    private var waiters: [Waiter] = []

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let cancelNow = lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    waiters.append(Waiter(id: id, deadline: now + duration, continuation: continuation))
                    return false
                }
                if cancelNow {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let removed = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    func waitUntilWaiting() async {
        while lock.withLock({ waiters.isEmpty }) {
            await Task.yield()
        }
    }

    func advance(by delta: Duration) async {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            now += delta
            let due = waiters.filter { $0.deadline <= now }.map(\.continuation)
            waiters.removeAll { $0.deadline <= now }
            return due
        }
        for continuation in ready {
            continuation.resume()
        }
        await Task.yield()
    }
}

@MainActor
private final class FakeScreenCaptureBackend: PerceptionScreenCaptureBackend {
    var startCount = 0
    var stopCount = 0
    var captureOnceCount = 0
    var nextOneShot: Data?

    func invalidateDisplays() {}

    func startStream(key: PerceptionScreenCapture.StreamKey,
                     frames: PerceptionFrameStore,
                     generation: UInt64,
                     sampleQueue: DispatchQueue,
                     onStop: @escaping @Sendable (UInt64) -> Void) async -> (any PerceptionStreamHandle)? {
        startCount += 1
        return FakeStreamHandle { [weak self] in
            self?.stopCount += 1
        }
    }

    func captureOnce(key: PerceptionScreenCapture.StreamKey,
                     crop: CGRect?,
                     encoder: PerceptionJPEGEncoder,
                     perfSlot: PerfTrace.Slot) async -> Data? {
        captureOnceCount += 1
        return nextOneShot
    }
}

@MainActor
private final class FakeStreamHandle: PerceptionStreamHandle {
    private let onStop: @MainActor () -> Void

    init(onStop: @escaping @MainActor () -> Void) {
        self.onStop = onStop
    }

    func stopCapture() async throws {
        onStop()
    }
}
