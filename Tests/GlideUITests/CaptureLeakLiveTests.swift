import AppKit
import GlideTestSupport
import Vision
import XCTest
@testable import GlideCore
@testable import Glide

/// Manual live-window image test for B1/B2 capture-visibility transitions (hybrid bar).
/// Skipped by default; run by hand with `HG_CAPTURE_LEAK_LIVE=1`.
@MainActor
final class CaptureLeakLiveTests: XCTestCase {
    private typealias CreateWindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    private final class FrameLog: @unchecked Sendable {
        let lock = NSLock()
        var frames: [(Double, CGImage?)] = []
        var stop = false
    }

    private nonisolated static func uptimeMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1e6
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    func testHybridHistoryAndTaskToConfirmationRevealWithoutOldContent() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["HG_CAPTURE_LEAK_LIVE"] == "1",
            "shows a real window and captures frames; run by hand with HG_CAPTURE_LEAK_LIVE=1"
        )
        _ = NSApplication.shared
        let suite = "app.glide.tests.capture-leak-live-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { InMemoryDefaults().removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        settings.hybridBar = true

        let studio = GlideStudioMode(defaults: defaults)
        studio.showCommandBarInCapture = false
        studio.showConfirmationInCapture = true

        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false

        let panel = CommandPanelController(
            settings: settings,
            offscreen: false,
            keys: keys,
            studioMode: studio,
            codexAccounts: CodexAccountTracker()
        )
        panel.currentInputEvent = { nil }
        var tasks: [Task<Bool, Never>] = []
        defer {
            panel.model.onStop()
            panel.hide()
            pump(0.3)
            tasks.forEach { $0.cancel() }
        }

        let symbol = try XCTUnwrap(dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage"),
                                   "CGWindowListCreateImage unavailable")
        let createImage = unsafeBitCast(symbol, to: CreateWindowImage.self)
        let window = try XCTUnwrap(
            NSApp.windows.last { String(describing: type(of: $0)).contains("CommandPanelWindow") },
            "CommandPanelWindow not found"
        )

        func captureTransition(
            label: String,
            forbiddenTokens: [String],
            requiredToken: String,
            trigger: () -> Void
        ) throws {
            let windowID = UInt32(window.windowNumber)
            let log = FrameLog()
            let sampler = Thread {
                while !log.stop {
                    let ts = Self.uptimeMs()
                    let image = createImage(.null, 8, windowID, 1)?.takeRetainedValue()
                    log.lock.lock()
                    log.frames.append((ts, image))
                    log.lock.unlock()
                }
            }
            sampler.start()
            pump(0.08)
            trigger()
            // Sample across the full 1.0 s captureRevealDelay plus revealed steady state.
            pump(1.55)
            log.stop = true
            Thread.sleep(forTimeInterval: 0.06)

            var seenFrames: [Data: String] = [:]
            var leaked: [String] = []
            var sawRequired = false
            for (_, image) in log.frames {
                guard let image, image.width > 4, image.height > 4 else { continue }
                var thumb = Data(count: 96 * 64)
                thumb.withUnsafeMutableBytes { buf in
                    if let ctx = CGContext(
                        data: buf.baseAddress,
                        width: 96,
                        height: 64,
                        bitsPerComponent: 8,
                        bytesPerRow: 96,
                        space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: 0
                    ) {
                        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 64))
                    }
                }
                guard thumb.contains(where: { $0 > 3 }) else { continue }
                for i in thumb.indices { thumb[i] /= 12 }
                let text: String
                if let cached = seenFrames[thumb] {
                    text = cached
                } else {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.usesLanguageCorrection = false
                    try? VNImageRequestHandler(cgImage: image).perform([request])
                    let recognized = (request.results ?? [])
                        .compactMap { $0.topCandidates(1).first?.string }
                        .joined(separator: " ")
                        .uppercased()
                    seenFrames[thumb] = recognized
                    text = recognized
                }
                for token in forbiddenTokens where text.contains(token) {
                    leaked.append("\(token) in '\(text)'")
                }
                if text.contains(requiredToken) {
                    sawRequired = true
                }
            }

            XCTAssertTrue(leaked.isEmpty, "\(label): old content leaked into revealed capture: \(leaked.prefix(3))")
            XCTAssertTrue(sawRequired, "\(label): confirmation card never became visible with '\(requiredToken)' (frames=\(log.frames.count))")
            XCTAssertGreaterThanOrEqual(window.frame.height, 120, "\(label): confirmation card height collapsed (\(window.frame.height) pt)")
        }

        // 1. Hybrid history -> confirmation
        panel.model.append(.user, "ROZMOWA prywatna jeden")
        panel.model.append(.agent, "ROZMOWA prywatna dwa")
        panel.model.append(.user, "ROZMOWA prywatna trzy")
        panel.model.append(.agent, "ROZMOWA prywatna cztery")
        panel.model.outcome = .done
        panel.model.panelIsKey = true
        panel.show()
        pump(0.6)

        try captureTransition(
            label: "hybrid historia -> pytanie",
            forbiddenTokens: ["ROZMOWA"],
            requiredToken: "PYTANIE"
        ) {
            tasks.append(Task { @MainActor in await panel.agentConfirm("PYTANIE do Jana?") })
        }

        panel.model.onStop()
        panel.model.panelIsKey = false
        panel.model.outcome = nil
        pump(0.35)

        // 2. Hybrid running task -> confirmation
        panel.model.phase = .acting
        panel.model.activity = "CZYNNOSC Klik Anna"
        panel.model.append(.agent, "ROZMOWA prywatna odpowiedz")
        panel.show()
        pump(0.6)

        try captureTransition(
            label: "hybrid zadanie -> pytanie",
            forbiddenTokens: ["CZYNNOSC", "ROZMOWA"],
            requiredToken: "PYTANIE"
        ) {
            tasks.append(Task { @MainActor in await panel.agentConfirm("PYTANIE do Jana?") })
        }
    }
}
