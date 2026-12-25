import AppKit
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

/// The orb at rest costs nothing, and every orb, shape and size stays inside its room.
@MainActor
final class OrbDrawingTests: XCTestCase {
    private typealias Orb = AppearanceStyle.Orb
    private typealias Shape = AppearanceStyle.OrbShape
    private let states: [OrbState] = [.idle, .listening(level: 0.7), .thinking, .acting, .asking, .answering, .done, .muted, .failed, .stopped]

    // MARK: Frames

    private final class Model: ObservableObject {
        @Published var style = AppearanceStyle()
        @Published var state = OrbState.idle
        @Published var hasLabel = false
    }
    private struct Live: View {
        @ObservedObject var model: Model
        var still = false
        var body: some View {
            OrbView(style: model.style, state: model.state, size: 44, hasLabel: model.hasLabel).padding(24).environment(\._accessibilityReduceMotion, still)
        }
    }

    /// A nearly transparent window in a corner: the system draws only windows that can be seen.
    private func open(_ model: Model, still: Bool = false) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 4, y: 4, width: 92, height: 92), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 0.02
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.contentView = NSHostingView(rootView: Live(model: model, still: still))
        window.orderFrontRegardless()
        return window
    }

    private func frames(in seconds: Double) async throws -> Int {
        let before = OrbView.drawnFrames
        try await Task.sleep(for: .seconds(seconds))
        return OrbView.drawnFrames - before
    }

    func testAnOrbAtRestDrawsNoFrames() async throws {
        let model = Model(), window = open(model)
        defer { window.close() }
        try await Task.sleep(for: .seconds(0.3))
        for state in states where state != .thinking && !state.isSameKind(as: .listening(level: 0)) {
            model.state = state
            let moving = try await frames(in: 1.6)
            let resting = try await frames(in: 1)
            print("ORB frames \(state): \(moving) while settling, then \(resting) in a second")
            XCTAssertEqual(resting, 0, "\(state)")
            if state != .idle { XCTAssertGreaterThan(moving, 5, "\(state)") }
        }
    }

    func testReduceMotionSwitchesPosesWithoutMovement() async throws {
        let model = Model(), window = open(model, still: true)
        defer { window.close() }
        try await Task.sleep(for: .seconds(0.3))
        for state in states {
            model.state = state
            let drawn = try await frames(in: 0.4)
            XCTAssertLessThanOrEqual(drawn, 2, "\(state)")
            if state != .idle { XCTAssertGreaterThan(drawn, 0, "\(state)") }
        }
    }

    func testThinkingDrawsAndALongWaitDrawsLessOften() async throws {
        let model = Model(), window = open(model)
        defer { window.close() }
        model.state = .thinking
        try await Task.sleep(for: .seconds(0.3))
        let fresh = try await frames(in: 1)
        try await Task.sleep(for: .seconds(4.6))
        let long = try await frames(in: 1)
        print("ORB frames thinking: \(fresh) in a second, \(long) after five seconds")
        XCTAssertGreaterThan(fresh, 20)
        XCTAssertGreaterThan(long, 10)
        XCTAssertLessThanOrEqual(long, 32)
        model.state = .stopped
        try await Task.sleep(for: .seconds(1.6))
        let resting = try await frames(in: 1)
        XCTAssertEqual(resting, 0)
    }

    func testTheVoiceWakesTheOrbAndSilenceLetsItRest() async throws {
        let model = Model(), window = open(model)
        defer { window.close() }
        model.state = .listening(level: 0)
        try await Task.sleep(for: .seconds(1.6))
        let silent = try await frames(in: 0.5)
        XCTAssertEqual(silent, 0)
        let before = OrbView.drawnFrames
        for step in 0..<50 {
            model.state = .listening(level: 0.5 + 0.4 * sin(Double(step) / 3))
            try await Task.sleep(for: .milliseconds(20))
        }
        let talking = OrbView.drawnFrames - before
        XCTAssertGreaterThan(talking, 20)
        model.state = .listening(level: 0)
        try await Task.sleep(for: .seconds(2))
        let after = try await frames(in: 0.5)
        XCTAssertEqual(after, 0)
        print("ORB frames listening: \(silent) in silence, \(talking) while talking, \(after) after")
    }

    func testALabelFadesTheSignOnARestingOrbAndThenItRests() async throws {
        for still in [false, true] {
            let model = Model()
            model.state = .stopped
            let window = open(model, still: still)
            defer { window.close() }
            try await Task.sleep(for: .seconds(0.5))
            for hasLabel in [true, false] {
                model.hasLabel = hasLabel
                let drawn = try await frames(in: 0.5), resting = try await frames(in: 0.5)
                XCTAssertGreaterThan(drawn, 0, "label \(hasLabel), still \(still)")
                if still { XCTAssertLessThanOrEqual(drawn, 2) }
                XCTAssertEqual(resting, 0, "label \(hasLabel), still \(still)")
            }
        }
    }

    func testANewLookOnARestingOrbIsDrawnAndRestsAgain() async throws {
        let model = Model(), window = open(model)
        defer { window.close() }
        try await Task.sleep(for: .seconds(0.4))
        for orb in Orb.allCases {
            model.style.orb = orb
            model.style.palette = orb == .wave ? .lime : .neon
            model.style.orbShape = orb == .drop ? .tile : .bare
            let drawn = try await frames(in: 1.2), resting = try await frames(in: 0.4)
            XCTAssertGreaterThan(drawn, 0, "\(orb)")
            XCTAssertEqual(resting, 0, "\(orb)")
        }
    }

    // MARK: Picture

    private func bitmap(_ view: some View, width: CGFloat, height: CGFloat) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// A dark window gets a stronger shadow, so both are named here and nothing depends on the look another test left.
    /// On macOS 26 up to 0.063 of the open clasp's shadow reaches the edge in a dark window, on macOS 27 none.
    func testTheViewDrawsOffscreenOutsideItsFrameAndInsideItsMargin() throws {
        for (scheme, faint) in [(ColorScheme.light, 0.03), (.dark, 0.07)] {
            for size in [28.0, 44, 64] {
                let margin = OrbView.margin(size: size), side = size + 2 * margin
                for orb in Orb.allCases {
                    for shape in Shape.allCases {
                        for state in states {
                            let view = OrbView(style: AppearanceStyle(orb: orb, orbShape: shape), state: state, size: size).environment(\.colorScheme, scheme)
                            XCTAssertEqual(NSHostingView(rootView: view).fittingSize, NSSize(width: size, height: size))
                            let rep = try bitmap(view, width: side, height: side)
                            let name = "\(orb) \(shape) \(state) at \(size), \(scheme)"
                            let middle = (0..<rep.pixelsWide).map { rep.colorAt(x: $0, y: rep.pixelsHigh / 2)?.alphaComponent ?? 0 }
                            XCTAssertGreaterThan(middle.max() ?? 0, 0.5, "\(name) is drawn")
                            var edge = 0.0
                            for place in stride(from: 0, to: rep.pixelsWide, by: 3) {
                                let down = min(place, rep.pixelsHigh - 1)
                                for (x, y) in [(place, 0), (place, rep.pixelsHigh - 1), (0, down), (rep.pixelsWide - 1, down)] {
                                    edge = max(edge, Double(rep.colorAt(x: x, y: y)?.alphaComponent ?? 0))
                                }
                            }
                            XCTAssertLessThan(edge, faint, "\(name) is cut off")
                        }
                    }
                }
            }
        }
    }

    /// The hump moves the crossbar and the ribbons behind it, never the crescents.
    func testTheCrescentsStandStill() {
        var bent = OrbPose()
        bent.crest = 1.02
        let logo = OrbDrawing(pose: OrbPose(), colors: AppearanceStyle().colors, size: 44)
        for shift in stride(from: -140.0, through: 140, by: 20) {
            bent.shift = shift
            let drawing = OrbDrawing(pose: bent, colors: AppearanceStyle().colors, size: 44)
            for point in OrbLogo.leftCrescent + OrbLogo.rightCrescent {
                let moved = drawing.place(point.x, point.y), own = logo.place(point.x, point.y)
                XCTAssertLessThan(hypot(moved.x - own.x, moved.y - own.y), 0.15, "at \(point) with a shift of \(shift)")
            }
        }
    }

    func testDrawingIsCheap() throws {
        var motion = OrbMotion(orb: .drop, state: .thinking)
        for orb in Orb.allCases {
            motion.change(to: orb)
            for _ in 0..<60 { motion.step(1.0 / 60) }
            let context = try XCTUnwrap(CGContext(data: nil, width: 184, height: 184, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: 2, y: 2)
            let renderer = ImageRenderer(content: Still(pose: motion.pose, style: AppearanceStyle(orb: orb), size: 44))
            let start = CACurrentMediaTime()
            for _ in 0..<100 {
                motion.step(1.0 / 60)
                renderer.content = Still(pose: motion.pose, style: AppearanceStyle(orb: orb), size: 44)
                renderer.render { _, draw in draw(context) }
            }
            let cost = (CACurrentMediaTime() - start) * 10
            print("ORB cost \(orb): \(String(format: "%.2f", cost)) ms a frame at 44 pt, software drawing at 2x")
            XCTAssertLessThan(cost, 16)
        }
    }

    private struct Still: View {
        var pose: OrbPose
        var style: AppearanceStyle
        var size: CGFloat

        var body: some View {
            let side = size + 2 * OrbDrawing.margin(size: size)
            Canvas { context, area in
                OrbDrawing(pose: pose, colors: style.colors, shape: style.orbShape, size: size, onDark: true)
                    .draw(in: context, center: CGPoint(x: area.width / 2, y: area.height / 2))
            }
            .frame(width: side, height: side)
        }
    }
}
