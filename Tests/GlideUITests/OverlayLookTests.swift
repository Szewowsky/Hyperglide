import AppKit
import QuartzCore
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// The marks in the look chosen in Settings.
@MainActor
final class OverlayLookTests: XCTestCase {
    private static let area = CGRect(x: 0, y: 0, width: 260, height: 140)
    private static let target = CGRect(x: 140, y: 34, width: 84, height: 28)

    override func tearDown() async throws { AppearanceStore.shared.set(AppearanceStyle()) }

    private func style(_ line: AppearanceStyle.Line = .clean, motion: AppearanceStyle.Motion = .smooth, plate: Bool = false,
                       palette: AppearanceStyle.Palette = .logo) -> AppearanceStyle {
        var style = AppearanceStyle(captionPlate: plate)
        style.line = line
        style.motion = motion
        style.palette = palette
        return style
    }

    private func plan(_ kind: Annotation.Kind, _ look: AppearanceStyle, at target: CGRect = target, label: String? = "Kliknij tutaj",
                      color: NSColor? = nil, step: Int? = nil, in area: CGRect = area) throws -> OverlayAnnotationPlan {
        let wave = (0...9).map { CGPoint(x: target.minX - 60 + CGFloat($0) * 14, y: target.midY + 24 + ($0 % 2 == 0 ? -9 : 9)) }
        return try XCTUnwrap(OverlayDrawing.plan(for: .init(kind: kind, rect: target, points: kind == .path ? wave : [], label: label, color: color),
                                                 step: step, look: look, in: area))
    }

    private func line(_ plan: OverlayAnnotationPlan) throws -> [CGPoint] {
        try XCTUnwrap(plan.elements.compactMap { part -> [CGPoint]? in
            if case let .stroke(path, _, _) = part { return OverlayShapes.lines(of: path).first }
            return nil
        }.first)
    }

    private func caption(_ plan: OverlayAnnotationPlan) -> CGRect? {
        plan.elements.compactMap { if case let .pill(_, frame) = $0 { return frame } else { return nil } }.first
    }

    // MARK: Geometry

    func testAnArrowLeavesItsCaptionLevelAndMeetsTheTargetHeadOn() throws {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800)
        for target in [CGRect(x: 560, y: 380, width: 90, height: 30), CGRect(x: 4, y: 4, width: 40, height: 20),
                       CGRect(x: 1150, y: 770, width: 46, height: 26), CGRect(x: 0, y: 200, width: 300, height: 400)] {
            let plan = try plan(.arrow, style(), at: target, in: screen)
            let points = try line(plan), frame = try XCTUnwrap(caption(plan))
            guard case let .head(tip, angle, _)? = plan.elements.dropFirst().first else { return XCTFail("no head") }
            XCTAssertTrue(screen.contains(frame), "\(target)")
            XCTAssertFalse(frame.intersects(target), "\(target)")
            XCTAssertFalse(target.contains(tip))
            XCTAssertEqual(tip, points.last)
            let before = points[points.count - 4]
            XCTAssertEqual(cos(atan2(tip.y - before.y, tip.x - before.x) - angle), 1, accuracy: 0.03, "\(target)")
            XCTAssertEqual(abs(sin(2 * angle)), 0, accuracy: 0.001, "perpendicular to an edge")
        }
    }

    func testMarksKeepToTheAreaGiven() throws {
        for size in [CGSize(width: 100, height: 44), CGSize(width: 260, height: 140)] {
            let area = CGRect(origin: .zero, size: size)
            let target = CGRect(x: size.width * 0.62, y: size.height * 0.12, width: size.width * 0.26, height: size.height * 0.24)
            let plan = try plan(.arrow, style(), at: target, label: size.width > 200 ? "Tutaj" : nil, in: area)
            XCTAssertTrue(area.contains(plan.bounds), "\(plan.bounds) in \(area)")
        }
    }

    func testSmoothingKeepsTheEndsAndTheShapeOfASharpCorner() {
        let check = [CGPoint(x: 0, y: 40), CGPoint(x: 30, y: 70), CGPoint(x: 100, y: 0)]
        let points = OverlayShapes.smoothed(check)
        XCTAssertEqual(points.first, check.first)
        XCTAssertEqual(points.last, check.last)
        XCTAssertGreaterThan(points.map(\.y).max() ?? 0, 60)
        XCTAssertEqual(OverlayShapes.wobbled(points), OverlayShapes.wobbled(points))
        XCTAssertEqual(OverlayShapes.wobbled(points).last, points.last)
    }

    // MARK: Color

    func testOneLineColorStandsOutFromWhiteAndBlackAndAGivenColorWins() throws {
        for palette in AppearanceStyle.Palette.allCases {
            var look = style(palette: palette)
            look.customHex = "#ffe000"
            let ink = OverlayInk(look: look), line = try XCTUnwrap(ink.line.usingColorSpace(.sRGB))
            let light = HexColor(red: line.redComponent, green: line.greenComponent, blue: line.blueComponent).luminance
            XCTAssertGreaterThan((light + 0.05) / 0.05, 3, "\(palette) on black")
            if palette == .graphite {
                XCTAssertGreaterThan(ink.shadowOpacity, 0.9, "a white line leans on its shadow")
            } else {
                XCTAssertGreaterThanOrEqual(1.05 / (light + 0.05), 2.99, "\(palette) on white")
            }
        }
        XCTAssertEqual(OverlayInk(look: style(), color: .systemRed).line, .systemRed)
        XCTAssertNil(try plan(.box, style()).color)
        XCTAssertEqual(try plan(.box, style(), color: .systemRed).color, .systemRed)
    }

    // MARK: Motion

    private func animations(_ layer: CALayer) -> [CAAnimation] {
        (layer.animationKeys() ?? []).compactMap(layer.animation(forKey:)) + (layer.sublayers ?? []).flatMap(animations)
            + (layer.mask.map(animations) ?? [])
    }

    func testAMarkIsDrawnQuicklyAndNothingRunsAfterwards() throws {
        let kinds: [Annotation.Kind] = [.arrow, .box, .circle, .highlight, .note, .path]
        for motion in AppearanceStyle.Motion.allCases {
            for kind in kinds {
                let plan = try plan(kind, style(motion: motion))
                let start = CACurrentMediaTime()
                let moving = animations(OverlayDrawing.makeLayer(for: plan, scale: 2, animated: true))
                XCTAssertFalse(moving.isEmpty, "\(kind) \(motion)")
                XCTAssertTrue(moving.allSatisfy { $0.repeatCount == 0 && $0.beginTime + $0.duration < start + 1 }, "\(kind) \(motion)")
                if motion == .instant { XCTAssertEqual(moving.map(\.duration), [0.09]) }
                XCTAssertTrue(animations(OverlayDrawing.makeLayer(for: plan, scale: 2, animated: false)).isEmpty)
            }
        }
    }

    // MARK: Live look

    func testAnotherLookRecolorsTheCursorAndLeavesTheMarksOnScreen() throws {
        let overlay = OverlayController(studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true)
        let id = overlay.showAnnotation(.init(kind: .box, rect: CGRect(x: 300, y: 300, width: 80, height: 30), points: [], label: "Tutaj", color: nil))
        XCTAssertFalse(overlay.cursorColorsForTesting.isEmpty)
        AppearanceStore.shared.set(style(palette: .flamingo))
        XCTAssertTrue(overlay.cursorColorsForTesting.allSatisfy { $0 == Brand.accent.cgColor })
        XCTAssertEqual(overlay.currentPlanForTesting(id)?.look.palette, .logo)
        XCTAssertEqual(overlay.annotationCountForTesting, 1)
    }

    func testTheAgentsNameKeepsClearOfTextsAndTheScreensEdge() throws {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800), size = CGSize(width: 80, height: 22)
        func frame(_ tip: CGPoint, _ plans: [OverlayAnnotationPlan], current: CGPoint? = nil) -> CGRect {
            let place = OverlayDrawing.cursorNamePlace(at: tip, size: size, among: plans, in: screen, current: current)
            return CGRect(origin: CGPoint(x: tip.x + place.x, y: tip.y + place.y), size: size)
        }
        let open = CGPoint(x: 600, y: 400)
        XCTAssertEqual(OverlayDrawing.cursorNamePlace(at: open, size: size, among: [], in: screen), OverlayDrawing.cursorNamePlace)
        for kind in [Annotation.Kind.box, .circle, .highlight, .arrow] {
            for target in [CGRect(x: 560, y: 380, width: 84, height: 28), CGRect(x: 1100, y: 740, width: 84, height: 28), CGRect(x: 10, y: 10, width: 60, height: 24)] {
                let plan = try plan(kind, style(), at: target, label: "Eksportuj film", in: screen), text = try XCTUnwrap(caption(plan))
                let tip = CGPoint(x: target.midX, y: target.midY), name = frame(tip, [plan])
                XCTAssertFalse(name.intersects(text.insetBy(dx: -7.9, dy: -7.9)), "\(kind) \(target)")
                XCTAssertTrue(screen.insetBy(dx: 7.9, dy: 7.9).contains(name), "\(kind) \(target)")
                XCTAssertFalse(name.contains(tip))
            }
        }
        // A new mark that is nowhere near it does not move the name.
        let above = CGPoint(x: 8, y: -34)
        XCTAssertEqual(OverlayDrawing.cursorNamePlace(at: open, size: size, among: [], in: screen, current: above), above)
    }

    func testTheAgentsNameStepsAsideForACaptionAndComesBack() throws {
        let overlay = OverlayController(studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true)
        try XCTSkipIf(overlay.cursorNameFramesForTesting.isEmpty, "Requires a display")
        let visible = OverlayDrawing.visibleFrame(near: .zero), tip = CGPoint(x: visible.midX, y: visible.midY)
        overlay.moveAgentCursor(to: tip, duration: 0)
        let usual = try XCTUnwrap(overlay.cursorNameFramesForTesting.first)
        XCTAssertEqual(usual.minX - tip.x, 15, accuracy: 0.01)
        let id = overlay.showAnnotation(.init(kind: .box, rect: CGRect(x: tip.x - 45, y: tip.y - 16, width: 84, height: 28), points: [],
                                              label: "Eksportuj film", color: nil))
        let text = try XCTUnwrap(overlay.currentPlanForTesting(id).flatMap(caption))
        XCTAssertTrue(usual.intersects(text))
        XCTAssertTrue(overlay.cursorNameFramesForTesting.allSatisfy { !$0.intersects(text.insetBy(dx: -7.9, dy: -7.9)) })
        overlay.moveAgentCursor(to: CGPoint(x: tip.x, y: tip.y - 250), duration: 0.2)
        XCTAssertEqual(try XCTUnwrap(overlay.cursorNameFramesForTesting.first).minX - tip.x, 15, accuracy: 0.01)
    }

    func testTheSampleIsDrawnOffscreenEvenAtThumbnailSize() throws {
        for kind in HintSampleView.Kind.allCases {
            let view = HintSampleView(style: style(palette: .flamingo), kind: kind, caption: nil, target: CGRect(x: 60, y: 8, width: 28, height: 12))
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 100, height: 44)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            var inked = 0
            for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 { inked += 1 } }
            XCTAssertGreaterThan(inked, 40, "\(kind)")
        }
    }

    func testTheSampleStandsUprightInAWindow() throws {
        let host = NSHostingView(rootView: HintSampleView(style: style(plate: true), caption: "Kliknij tutaj", target: CGRect(x: 180, y: 12, width: 80, height: 28)))
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 120)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func canvas(_ view: NSView) -> HintSampleCanvas? { view as? HintSampleCanvas ?? view.subviews.lazy.compactMap(canvas).first }
        let layer = try XCTUnwrap(canvas(host)?.layer?.sublayers?.first)
        XCTAssertTrue(layer.contentsAreFlipped())
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        // The caption's plate lies below the target's middle, never above it.
        let scale = rep.pixelsHigh / 120
        func dark(_ rows: Range<Int>) -> Int {
            rows.reduce(0) { sum, y in sum + (0..<rep.pixelsWide).count { (rep.colorAt(x: $0, y: y * scale)?.alphaComponent ?? 0) > 0.85 } }
        }
        XCTAssertGreaterThan(dark(60..<120), dark(0..<60))
    }

    func testStepsOfTheSampleAreNumberedArrowsInsideTheView() {
        let area = CGRect(x: 0, y: 0, width: 300, height: 150)
        let view = HintSampleView(style: style(), kind: .steps, caption: "Wrzuć nagranie\nWybierz styl\nEksportuj",
                                  target: CGRect(x: 180, y: 60, width: 90, height: 30))
        let plans = view.plans(in: area), captions = plans.compactMap(caption)
        XCTAssertEqual(plans.map(\.step), [1, 2, 3])
        XCTAssertTrue(plans.allSatisfy { area.contains($0.bounds) })
        for (index, frame) in captions.enumerated() {
            XCTAssertFalse(captions.dropFirst(index + 1).contains { $0.intersects(frame) })
        }
    }
}
