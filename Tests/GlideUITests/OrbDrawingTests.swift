import AppKit
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

/// The orb at rest costs nothing, and every orb, shape and size stays inside its room. Pictures are written only when
/// GLIDE_ORB_SNAPSHOTS names a folder.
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

    func testTheViewDrawsOffscreenOutsideItsFrameAndInsideItsMargin() throws {
        for size in [28.0, 44, 64] {
            let margin = OrbView.margin(size: size), side = size + 2 * margin
            for orb in Orb.allCases {
                for shape in Shape.allCases {
                    for state in states {
                        let view = OrbView(style: AppearanceStyle(orb: orb, orbShape: shape), state: state, size: size)
                        XCTAssertEqual(NSHostingView(rootView: view).fittingSize, NSSize(width: size, height: size))
                        let rep = try bitmap(view, width: side, height: side)
                        let name = "\(orb) \(shape) \(state) at \(size)"
                        let middle = (0..<rep.pixelsWide).map { rep.colorAt(x: $0, y: rep.pixelsHigh / 2)?.alphaComponent ?? 0 }
                        XCTAssertGreaterThan(middle.max() ?? 0, 0.5, "\(name) is drawn")
                        for place in stride(from: 0, to: rep.pixelsWide, by: 3) {
                            let edges = [(place, 0), (place, rep.pixelsHigh - 1), (0, min(place, rep.pixelsHigh - 1)), (rep.pixelsWide - 1, min(place, rep.pixelsHigh - 1))]
                            for (x, y) in edges { XCTAssertLessThan(rep.colorAt(x: x, y: y)?.alphaComponent ?? 0, 0.03, "\(name) is cut off") }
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

    // MARK: Contact sheets

    private struct Still: View {
        var pose: OrbPose
        var style: AppearanceStyle
        var size: CGFloat
        var onDark = true

        var body: some View {
            let side = size + 2 * OrbDrawing.margin(size: size)
            Canvas { context, area in
                OrbDrawing(pose: pose, colors: style.colors, shape: style.orbShape, size: size, onDark: onDark)
                    .draw(in: context, center: CGPoint(x: area.width / 2, y: area.height / 2))
            }
            .frame(width: side, height: side)
        }
    }

    private func save(_ name: String, onDark: Bool, scale: CGFloat = 2, _ rows: [[Still]]) throws {
        guard let folder = ProcessInfo.processInfo.environment["GLIDE_ORB_SNAPSHOTS"], !folder.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let sheet = VStack(alignment: .leading, spacing: 0) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(spacing: 0) { ForEach(rows[row].indices, id: \.self) { rows[row][$0] } }
            }
        }
        .padding(8)
        .background(onDark ? Color(HexColor(0x15171f)) : Color(HexColor(0xf1f2f5)))
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + (onDark ? "-dark" : "-light") + ".png"))
    }

    private func settled(_ orb: Orb, _ state: OrbState) -> OrbPose { OrbMotion(orb: orb, state: state).pose }

    func testContactSheets() throws {
        for onDark in [true, false] {
            func still(_ style: AppearanceStyle, _ state: OrbState, _ size: CGFloat) -> Still {
                Still(pose: settled(style.orb, state), style: style, size: size, onDark: onDark)
            }
            try save("states", onDark: onDark, Orb.allCases.map { orb in states.map { still(AppearanceStyle(orb: orb), $0, 44) } })
            try save("palettes", onDark: onDark, [Array(AppearanceStyle.Palette.allCases.prefix(4)), Array(AppearanceStyle.Palette.allCases.dropFirst(4).prefix(4))].map { palettes in
                palettes.flatMap { palette in
                    var style = AppearanceStyle()
                    style.palette = palette
                    return [still(style, .idle, 52), still(style, .listening(level: 0.7), 52)]
                }
            })
            try save("shapes", onDark: onDark, Shape.allCases.map { shape in
                Orb.allCases.flatMap { orb in [OrbState.idle, .listening(level: 0.6), .failed].map { still(AppearanceStyle(orb: orb, orbShape: shape), $0, 44) } }
            })
            try save("sizes", onDark: onDark, [28, 36, 44, 64].map { size in
                [OrbState.idle, .listening(level: 0.7), .thinking, .asking, .done, .failed].map { still(AppearanceStyle(), $0, size) }
            })
        }
    }

    /// Large, to see how the ribbons bend at the ends of the hump's way.
    func testCloseUps() throws {
        for orb in Orb.allCases {
            var rows: [[Still]] = []
            for state in [OrbState.thinking, .listening(level: 1), .answering, .done] {
                var motion = OrbMotion(orb: orb, state: .idle)
                motion.change(to: state)
                rows.append((0..<7).map { _ in
                    for _ in 0..<18 { motion.step(1.0 / 60) }
                    return Still(pose: motion.pose, style: AppearanceStyle(orb: orb), size: 44)
                })
            }
            try save("closeup-\(orb)", onDark: true, scale: 4, rows)
        }
    }

    func testMotionStrips() throws {
        let story: [(OrbState, Double)] = [(.listening(level: 0.8), 0.7), (.thinking, 1.6), (.answering, 0.6), (.done, 0.7)]
        for orb in [Orb.buddy, .wave, .drop, .clasp, .frame] {
            var motion = OrbMotion(orb: orb, state: .idle)
            var rows: [[Still]] = []
            for (state, seconds) in story {
                motion.change(to: state)
                var row = [Still(pose: motion.pose, style: AppearanceStyle(orb: orb), size: 44)]
                for step in 1...Int(seconds * 60) {
                    motion.step(1.0 / 60)
                    let every = max(1, Int(seconds * 60) / 9)
                    // The first moments tell the most.
                    if row.count < 10, step <= 12 ? step % 3 == 0 : step % every == 0 { row.append(Still(pose: motion.pose, style: AppearanceStyle(orb: orb), size: 44)) }
                }
                rows.append(row)
            }
            try save("motion-\(orb)", onDark: true, rows)
        }
    }
}
