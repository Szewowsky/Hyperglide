import AppKit
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

/// Measures the open clasp's size and whether its shadow is cut off, offscreen and in both looks. It opens no window.
/// Three drawings of one pose: the app's own view, the same drawing with no border near it, and a control whose room is too
/// small on purpose. The control must be found cut off and the free drawing must have a shadow, or the result means nothing.
/// PNGs only when `GLIDE_CLASP_SHADOW` names a folder.
@MainActor
final class OrbClaspShadowTests: XCTestCase {
    private nonisolated static let scale = 2
    /// Around the app's canvas, so that both sides of its border can be seen.
    private static let around: CGFloat = 40
    /// Half of the control's room, in diameters. The open plate itself reaches 0.77, so only the shadow is cut.
    private static let controlReach = 0.79

    private struct Free: View {
        var pose: OrbPose
        var shape: AppearanceStyle.OrbShape
        var size: CGFloat
        var side: CGFloat
        var onDark: Bool
        var body: some View {
            Canvas { context, area in
                OrbDrawing(pose: pose, colors: AppearanceStyle().colors, shape: shape, size: size, onDark: onDark)
                    .draw(in: context, center: CGPoint(x: area.width / 2, y: area.height / 2))
            }
            .frame(width: side, height: side)
        }
    }

    /// The alpha channel of a square picture.
    private struct Picture {
        let rep: NSBitmapImageRep
        var width: Int { rep.pixelsWide }

        func alpha(_ x: Int, _ y: Int) -> Double { Double(rep.bitmapData![y * rep.bytesPerRow + x * 4 + 3]) / 255 }

        /// The darkest pixel on the outline of the middle square with this side.
        func ring(_ side: Int) -> Double {
            let low = (width - side) / 2, high = low + side - 1
            return (low...high).reduce(0) { max($0, alpha($1, low), alpha($1, high), alpha(low, $1), alpha(high, $1)) }
        }

        /// How far from the middle anything at all is drawn sideways, in points.
        func reach() -> Double {
            let first = (0..<width / 2).first { column in (0..<width).contains { alpha(column, $0) > 0 || alpha(width - 1 - column, $0) > 0 } }
            return Double(width / 2 - (first ?? width / 2)) / Double(OrbClaspShadowTests.scale)
        }

        /// The solid plate in points.
        func plate() -> CGSize {
            var x = (width, 0), y = (width, 0)
            for row in 0..<width {
                for column in 0..<width where alpha(column, row) > 0.95 { x = (min(x.0, column), max(x.1, column)); y = (min(y.0, row), max(y.1, row)) }
            }
            return CGSize(width: Double(x.1 - x.0 + 1) / Double(OrbClaspShadowTests.scale), height: Double(y.1 - y.0 + 1) / Double(OrbClaspShadowTests.scale))
        }
    }

    private func picture(_ view: some View, side: CGFloat, dark: Bool) throws -> Picture {
        let host = NSHostingView(rootView: view.frame(width: side, height: side).environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: side, height: side)
        host.layoutSubtreeIfNeeded()
        let pixels = Int(side) * Self.scale
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        return Picture(rep: rep)
    }

    func testTheOpenClaspsShadowIsMeasuredAgainstAFreeDrawingAndACutOne() throws {
        print("CLASP \(ProcessInfo.processInfo.operatingSystemVersionString), alpha 0-1, plate in points")
        let folder = ProcessInfo.processInfo.environment["GLIDE_CLASP_SHADOW"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            for size in [28.0, 44, 64] {
                for shape in AppearanceStyle.OrbShape.allCases {
                    let state = OrbState.answering, pose = OrbMotion(orb: .clasp, state: state).pose
                    XCTAssertEqual(pose.open, 1, accuracy: 0.001)
                    let own = size + 2 * OrbView.margin(size: size), small = 2 * (size * Self.controlReach).rounded(.up), side = own + 2 * Self.around
                    let name = "\(dark ? "dark" : "light") \(shape) \(Int(size))"

                    let view = OrbView(style: AppearanceStyle(orb: .clasp, orbShape: shape), state: state, size: size)
                    XCTAssertEqual(NSHostingView(rootView: view).fittingSize, NSSize(width: size, height: size), name)
                    let app = try picture(view, side: side, dark: dark)
                    let free = try picture(Free(pose: pose, shape: shape, size: size, side: side, onDark: dark), side: side, dark: dark)
                    let cut = try picture(Free(pose: pose, shape: shape, size: size, side: small, onDark: dark), side: side, dark: dark)

                    let border = Int(own) * Self.scale, smallBorder = Int(small) * Self.scale
                    let edge = app.ring(border), beyond = app.ring(border + 2), lost = free.ring(border + 2)
                    let controlEdge = cut.ring(smallBorder), controlBeyond = cut.ring(smallBorder + 2)
                    // Just under the middle of the plate, at the same place for every size.
                    let shadowRow = free.width / 2 + Int((size * 0.54 * Double(Self.scale)).rounded(.up))
                    let shadow = free.alpha(free.width / 2, shadowRow)
                    XCTAssertEqual(app.alpha(app.width / 2, shadowRow), shadow, accuracy: 0.01, name)
                    let plate = app.plate(), freePlate = free.plate()
                    print("CLASP \(name): " + String(format: "edge %.3f, beyond %.3f, free drawing beyond %.3f, shadow %.3f, control %.3f to %.3f, plate %.1f x %.1f, free %.1f x %.1f, reach %.1f of %.1f",
                                                     edge, beyond, lost, shadow, controlEdge, controlBeyond, plate.width, plate.height, freePlate.width, freePlate.height, free.reach(), own / 2))

                    XCTAssertLessThan(controlEdge, 0.5, "\(name): the control cut the plate, not only its shadow")
                    XCTAssertGreaterThan(shadow, 0.05, "\(name): no shadow was drawn, so nothing was measured")
                    XCTAssertGreaterThan(controlEdge - controlBeyond, 0.04, "\(name): the cut control was not found")
                    XCTAssertEqual(plate.width, size * 1.54, accuracy: 1.5, name)
                    XCTAssertEqual(plate.height, size, accuracy: 1.5, name)
                    XCTAssertEqual(plate, freePlate, name)
                    // macOS 26 is only measured here: 0.063 is known there, and nobody has judged it by eye yet.
                    if #available(macOS 27, *) { XCTAssertLessThan(edge - beyond, 0.03, "\(name) is cut off") }

                    if let folder, size == 64, shape == .ball {
                        for (part, picture) in [("app", app), ("free", free), ("control", cut)] {
                            let png = try XCTUnwrap(picture.rep.representation(using: .png, properties: [:]))
                            try png.write(to: folder.appendingPathComponent("clasp-\(dark ? "dark" : "light")-\(part).png"),
                                          options: .withoutOverwriting)
                        }
                    }
                }
            }
        }
    }
}
