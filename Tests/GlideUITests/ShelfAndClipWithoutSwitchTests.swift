import CoreMedia
import CoreVideo
import GlideCore
import GlideTestSupport
import ScreenCaptureKit
import XCTest
@testable import Glide

/// The Shelf and Astra clips while no app has “No screenshots”. Written against the code before the switch reached them (424a910e);
/// nothing here may change with it. No real capture.
@MainActor
final class ShelfAndClipWithoutSwitchTests: XCTestCase {
    func testTheShelfAsksForTheSamePicture() async throws {
        let backend = PictureTestBackend()
        let capture = PerceptionScreenCapture(backend: backend, keepWarmDuringIdle: { false })
        let canvas = Canvas(displayFrame: CGRect(x: 1440, y: -300, width: 2560, height: 1600), size: CGSize(width: 1920, height: 1200))
        let contents = try await NoteCapture.read(.screen, settings: AppSettings(defaults: InMemoryDefaults()), screenCapture: capture,
                                                  hasScreenPermission: { true }, screenTarget: { (7, canvas) })
        XCTAssertEqual(contents.jpeg, Data([1, 2, 3]))
        XCTAssertEqual(contents.quote, "")
        XCTAssertEqual(backend.log, ["once 7 1920x1200 whole"])
        XCTAssertEqual(backend.keys, [.init(displayID: 7, width: 1920, height: 1200)], "the whole screen, no area of its own")
    }

    func testTheSameClipConfiguration() {
        let made = AstraCapture.configuration(width: 1280, height: 800, frameInterval: 0.5, area: nil, capturesAudio: true)
        let plain = SCStreamConfiguration()
        XCTAssertEqual([made.width, made.height], [1280, 800])
        XCTAssertEqual(made.pixelFormat, kCVPixelFormatType_32BGRA)
        XCTAssertEqual(made.colorSpaceName as String, CGColorSpace.sRGB as String)
        XCTAssertTrue(made.showsCursor)
        XCTAssertEqual(made.queueDepth, 3)
        XCTAssertEqual(made.minimumFrameInterval, CMTime(value: 300, timescale: 600))
        XCTAssertEqual(made.sourceRect, plain.sourceRect, "no area of its own")
        XCTAssertEqual(made.destinationRect, plain.destinationRect)
        XCTAssertEqual(made.scalesToFit, plain.scalesToFit)
        XCTAssertTrue(made.capturesAudio)
        XCTAssertTrue(made.excludesCurrentProcessAudio)
        XCTAssertEqual([made.sampleRate, made.channelCount], [48_000, 1])
        if #available(macOS 15.0, *) { XCTAssertFalse(made.captureMicrophone) }
    }

    /// Also a silent one: nothing is said about sound that wasn't left out.
    func testTheSameClipGoesToTheModel() async throws {
        for audio in [Data("RIFF".utf8), Data()] {
            var sent: [(String, [Data], Data)] = []
            var results: [String] = []
            let clip = AstraClipController(
                isEnabled: true, prompt: AstraClipPolicy.prompt,
                startCapture: {}, finishCapture: { ([Data([1]), Data([2])], audio) }, cancelCapture: {},
                analyze: { prompt, frames, audio in
                    await MainActor.run { sent.append((prompt, frames, audio)) }
                    return "opis"
                },
                onResult: { results.append($0) })
            clip.shortcutPressed()
            for _ in 0..<500 where clip.status != .recording { try await Task.sleep(for: .milliseconds(2)) }
            clip.shortcutReleased()
            for _ in 0..<500 where results.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertEqual(results, ["opis"])
            XCTAssertEqual(sent.map(\.0), [AstraClipPolicy.prompt])
            XCTAssertEqual(sent.first?.1, [Data([1]), Data([2])])
            XCTAssertEqual(sent.first?.2, audio)
        }
        let recording = AstraClipPolicy.panelStatus(.recording, shortcut: "⌃⌥V")
        XCTAssertEqual(recording?.title, L10n.tr("astra.status.recording.title"))
    }
}
