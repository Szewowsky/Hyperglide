import CoreVideo
import GlideCore
import ImageIO
import ScreenCaptureKit
import XCTest
@testable import Glide

/// Pictures while no app has “No screenshots”. Written against the code before that switch existed (2db36fce); nothing here may
/// change with it. No real capture: the system is made up.
@MainActor
final class PictureWithoutSwitchTests: XCTestCase {
    static let canvas = Canvas(displayFrame: CGRect(x: 1440, y: -300, width: 2560, height: 1600), size: CGSize(width: 1280, height: 800))

    /// What a task and a note ask the system for, and what they get.
    static func requests(_ capture: PerceptionScreenCapture, _ backend: PictureTestBackend) async -> [String] {
        func ask(_ canvas: Canvas = canvas, crop: CGRect? = nil, note: Bool = false) async {
            let picture = await capture.jpeg(displayID: 7, canvas: canvas, crop: crop, notBefore: 0, startStreamIfNeeded: !note)
            await capture.waitForLifecycle()
            let size = picture.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            backend.log.append(size.map { "picture \($0.width)x\($0.height)" } ?? picture.map { "answer \($0.count)" } ?? "none")
        }
        await ask(note: true)
        capture.updateStreaming(phase: .thinking, policy: .auto)
        await ask()
        capture.recordTestFrame(PictureTestBackend.frame(1280, 800))
        await ask()
        await ask(crop: CGRect(x: 100, y: 50, width: 640, height: 400))
        await ask(note: true)
        let smaller = Canvas(displayFrame: canvas.displayFrame, size: CGSize(width: 1024, height: 640))
        await ask(smaller)
        capture.recordTestFrame(PictureTestBackend.frame(1280, 800))
        await ask(smaller)
        capture.updateStreaming(phase: .idle, policy: .auto)
        await capture.waitForLifecycle()
        capture.updateStreaming(phase: .acting, policy: .always)
        await ask()
        capture.updateStreaming(phase: .acting, policy: .never)
        await capture.waitForLifecycle()
        return backend.log
    }

    static let expected = [
        "once 7 1280x800 whole", "answer 3",
        "once 7 1280x800 whole", "start 7 1280x800", "answer 3",
        "picture 1280x800", "picture 640x400", "picture 1280x800",
        "once 7 1024x640 whole", "stop", "start 7 1024x640", "answer 3",
        "picture 1024x640", "stop",
        "once 7 1280x800 whole", "start 7 1280x800", "answer 3", "stop",
    ]

    func testTheSameRequestsAndPictures() async {
        let backend = PictureTestBackend()
        let log = await Self.requests(PerceptionScreenCapture(backend: backend, keepWarmDuringIdle: { false }), backend)
        XCTAssertEqual(log, Self.expected)
    }

    func testTheSameConfiguration() {
        for streaming in [false, true] {
            let made = PerceptionScreenCapture.configuration(for: .init(displayID: 7, width: 1280, height: 800), streaming: streaming)
            let plain = SCStreamConfiguration()
            XCTAssertEqual([made.width, made.height], [1280, 800])
            XCTAssertEqual(made.pixelFormat, kCVPixelFormatType_32BGRA)
            XCTAssertEqual(made.colorSpaceName as String, CGColorSpace.sRGB as String)
            XCTAssertTrue(made.showsCursor)
            XCTAssertFalse(made.capturesAudio)
            XCTAssertEqual(made.queueDepth, streaming ? 3 : plain.queueDepth)
            XCTAssertEqual(made.minimumFrameInterval, streaming ? CMTime(value: 1, timescale: 5) : plain.minimumFrameInterval)
            XCTAssertEqual(made.sourceRect, plain.sourceRect, "no area of its own")
            XCTAssertEqual(made.destinationRect, plain.destinationRect)
            XCTAssertEqual(made.scalesToFit, plain.scalesToFit)
        }
    }
}

/// Writes down what was asked of ScreenCaptureKit.
@MainActor
final class PictureTestBackend: PerceptionScreenCaptureBackend {
    var log: [String] = []
    var keys: [PerceptionScreenCapture.StreamKey] = []
    /// The answer to a single picture. nil: macOS didn't give one.
    var answer: @MainActor (PerceptionScreenCapture.StreamKey) -> Data? = { _ in Data([1, 2, 3]) }
    var startsStreams = true
    /// The next request of this kind ("once", "start") waits for `release()`.
    var holds: String?
    private(set) var isHolding = false
    private var held: CheckedContinuation<Void, Never>?

    func invalidateDisplays() {}

    func startStream(key: PerceptionScreenCapture.StreamKey, frames: PerceptionFrameStore, generation: UInt64, sampleQueue: DispatchQueue,
                     onStop: @escaping @Sendable (UInt64) -> Void) async -> (any PerceptionStreamHandle)? {
        log.append("start \(Self.name(key))")
        keys.append(key)
        await hold("start")
        return startsStreams ? Handle { [weak self] in self?.log.append("stop") } : nil
    }

    func captureOnce(key: PerceptionScreenCapture.StreamKey, crop: CGRect?, encoder: PerceptionJPEGEncoder,
                     perfSlot: PerfTrace.Slot) async -> Data? {
        log.append("once \(Self.name(key)) \(crop.map { "\($0)" } ?? "whole")")
        keys.append(key)
        let picture = answer(key)
        await hold("once")
        return picture
    }

    func release() {
        isHolding = false
        held?.resume()
        held = nil
    }

    private func hold(_ kind: String) async {
        guard holds == kind else { return }
        holds = nil
        isHolding = true
        await withCheckedContinuation { held = $0 }
    }

    private static func name(_ key: PerceptionScreenCapture.StreamKey) -> String { "\(key.displayID) \(key.width)x\(key.height)" }

    static func frame(_ width: Int, _ height: Int) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        return buffer!
    }

    private final class Handle: PerceptionStreamHandle {
        private let onStop: @MainActor () -> Void
        init(onStop: @escaping @MainActor () -> Void) { self.onStop = onStop }
        func stopCapture() async throws { onStop() }
    }
}
