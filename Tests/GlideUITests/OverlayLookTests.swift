import AppKit
import Metal
import QuartzCore
import SwiftUI
import XCTest
import GlideCore
@testable import Glide

/// The marks in the look chosen in Settings. With `HG_PICTURES=<folder>` it also draws contact sheets there.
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
        let overlay = OverlayController(studioMode: GlideStudioMode(), offscreen: true)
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
        let overlay = OverlayController(studioMode: GlideStudioMode(), offscreen: true)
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
            if let folder { try save(rep, folder, "sample-\(kind.rawValue)") }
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
        if let folder { try save(rep, folder, "sample-caption") }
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

    // MARK: Pictures

    private var folder: URL? { ProcessInfo.processInfo.environment["HG_PICTURES"].map { URL(fileURLWithPath: $0) } }

    private func save(_ rep: NSBitmapImageRep, _ folder: URL, _ name: String) throws {
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    /// What the window server would show `time` seconds from the start: Core Animation's own renderer, animations included.
    private func render(_ content: CALayer, size: CGSize, at time: CFTimeInterval, scale: CGFloat = 2) throws -> NSBitmapImageRep {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("no Metal") }
        let wide = Int(size.width * scale), high = Int(size.height * scale)
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: wide, height: high, mipmapped: false)
        description.usage = [.renderTarget, .shaderRead]
        description.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: description))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: space, kCARendererMetalCommandQueue: queue])
        let root = CALayer()
        root.frame = CGRect(x: 0, y: 0, width: wide, height: high)
        root.isGeometryFlipped = true
        content.anchorPoint = .zero
        content.position = .zero
        content.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        root.addSublayer(content)
        renderer.layer = root
        renderer.bounds = root.bounds
        CATransaction.flush()
        renderer.beginFrame(atTime: time, timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        buffer.commit()
        buffer.waitUntilCompleted()
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: wide * 4, bitsPerPixel: 32))
        let data = try XCTUnwrap(rep.bitmapData)
        texture.getBytes(data, bytesPerRow: wide * 4, from: MTLRegionMake2D(0, 0, wide, high), mipmapLevel: 0)
        for pixel in stride(from: 0, to: wide * high * 4, by: 4) { swap(&data[pixel], &data[pixel + 2]) }
        // The renderer's first row is the bottom one.
        let row = wide * 4
        for y in 0..<(high / 2) { for x in 0..<row { swap(&data[y * row + x], &data[(high - 1 - y) * row + x]) } }
        return rep
    }

    private enum Ground: String, CaseIterable { case white, gray, black, busy }

    /// A cell with a button on it, over `ground`.
    private func cell(_ ground: Ground, at origin: CGPoint, targets: [CGRect] = [target]) -> CALayer {
        let cell = CALayer()
        cell.frame = CGRect(origin: origin, size: Self.area.size)
        cell.masksToBounds = true
        switch ground {
        case .white: cell.backgroundColor = .white
        case .gray: cell.backgroundColor = NSColor(white: 0.5, alpha: 1).cgColor
        case .black: cell.backgroundColor = .black
        case .busy:
            let sky = CAGradientLayer()
            sky.frame = Self.area
            sky.colors = [0xf4c27a, 0xd0604f, 0x3a2a5c, 0x7fb7d8].map { NSColor(HexColor($0)).cgColor }
            sky.startPoint = .zero
            sky.endPoint = CGPoint(x: 1, y: 1)
            cell.addSublayer(sky)
            var seed = 7.0
            func random() -> CGFloat { seed += 1; let x = sin(seed * 127.1) * 43758.5453; return x - floor(x) }
            for _ in 0..<70 {
                let patch = CALayer()
                patch.frame = CGRect(x: random() * 260, y: random() * 140, width: 4 + random() * 30, height: 3 + random() * 16)
                patch.backgroundColor = NSColor(white: random(), alpha: 0.35).cgColor
                cell.addSublayer(patch)
            }
        }
        for target in targets {
            let button = CALayer()
            button.frame = target
            button.cornerRadius = 6
            let dark = ground == .black || ground == .busy
            button.backgroundColor = NSColor(white: ground == .white ? 0.92 : dark ? 0.2 : 0.62, alpha: 1).cgColor
            let title = OverlayDrawing.textLayer("Eksportuj", font: .systemFont(ofSize: min(13, target.height - 4)), color: dark ? .white : .black, wrapped: false, scale: 2)
            title.alignmentMode = .center
            title.frame = CGRect(x: 0, y: (target.height - 16) / 2, width: target.width, height: 16)
            button.addSublayer(title)
            cell.addSublayer(button)
        }
        return cell
    }

    func testDrawContactSheets() throws {
        guard let folder else { throw XCTSkip("HG_PICTURES is not set") }
        let kinds: [Annotation.Kind] = [.arrow, .box, .circle, .highlight, .path, .note], size = Self.area.size
        for ground in Ground.allCases {
            for plate in [false, true] {
                let sheet = CALayer()
                for (row, kind) in kinds.enumerated() {
                    for (column, line) in AppearanceStyle.Line.allCases.enumerated() {
                        let cell = cell(ground, at: CGPoint(x: CGFloat(column) * size.width, y: CGFloat(row) * size.height))
                        let plan = try plan(kind, style(line, plate: plate), label: kind == .note ? "Tu wyślesz gotowy film.\nWybierz format i jakość." : "Kliknij tutaj")
                        cell.addSublayer(OverlayDrawing.makeLayer(for: plan, scale: 2, animated: false, onLight: ground == .white))
                        sheet.addSublayer(cell)
                    }
                }
                let whole = CGSize(width: size.width * 5, height: size.height * CGFloat(kinds.count))
                try save(render(sheet, size: whole, at: CACurrentMediaTime()), folder, "\(ground.rawValue)-\(plate ? "plate" : "plain")")
            }
        }
        // The agent's cursor, and presentation mode.
        let agent = CALayer()
        for (row, palette) in [AppearanceStyle.Palette.logo, .flamingo, .lime].enumerated() {
            AppearanceStore.shared.set(style(palette: palette))
            for (column, ground) in Ground.allCases.enumerated() {
                let cell = cell(ground, at: CGPoint(x: CGFloat(column) * size.width, y: CGFloat(row) * size.height))
                let badge = CALayer()
                badge.position = CGPoint(x: 185, y: 50)
                let name = OverlayDrawing.buildCursorBadge(in: badge, scale: 2)
                let mark = try XCTUnwrap(OverlayDrawing.plan(for: .init(kind: row == 1 ? .box : .arrow, rect: Self.target, points: [], label: "Eksportuj film", color: nil),
                                                             presentationMode: true, step: 2, look: style(palette: palette), in: Self.area))
                name.frame.origin = OverlayDrawing.cursorNamePlace(at: badge.position, size: name.bounds.size, among: [mark], in: Self.area)
                cell.addSublayer(OverlayDrawing.makeLayer(for: mark, scale: 2, animated: false, presentationMode: true))
                cell.addSublayer(badge)
                agent.addSublayer(cell)
            }
        }
        try save(render(agent, size: CGSize(width: size.width * 4, height: size.height * 3), at: CACurrentMediaTime()), folder, "cursor-presentation")
        // Palettes and given colors, an arrow and a numbered box each, over the four grounds.
        let sheet = CALayer()
        var rows: [(AppearanceStyle, NSColor?)] = AppearanceStyle.Palette.allCases.filter { $0 != .custom }.map { (style(palette: $0), nil) }
        rows += [NSColor.systemYellow, .systemRed, .black].map { (style(), $0) }
        for (row, (look, color)) in rows.enumerated() {
            for (column, ground) in Ground.allCases.enumerated() {
                let cell = cell(ground, at: CGPoint(x: CGFloat(column) * size.width, y: CGFloat(row) * size.height))
                cell.addSublayer(OverlayDrawing.makeLayer(for: try plan(.arrow, look, color: color, step: 1), scale: 2, animated: false, onLight: ground == .white))
                sheet.addSublayer(cell)
            }
        }
        let steps = CALayer()
        for (column, ground) in Ground.allCases.enumerated() {
            let target = CGRect(x: 160, y: 55, width: 84, height: 28), rows = HintSampleView.rows(around: target, in: size)
            let cell = cell(ground, at: CGPoint(x: CGFloat(column) * size.width, y: 0), targets: rows)
            let view = HintSampleView(style: style(), kind: .steps, caption: "Wrzuć nagranie\nWybierz styl\nZapisz", target: target)
            view.plans(in: Self.area).forEach { cell.addSublayer(OverlayDrawing.makeLayer(for: $0, scale: 2, animated: false)) }
            steps.addSublayer(cell)
        }
        try save(render(steps, size: CGSize(width: size.width * 4, height: size.height), at: CACurrentMediaTime()), folder, "steps")
        try save(render(sheet, size: CGSize(width: size.width * 4, height: size.height * CGFloat(rows.count)), at: CACurrentMediaTime(), scale: 1.5),
                 folder, "palettes")
    }

    /// Both caption variants on every ground, also the one they were not meant for, and the agent's name on a screen with room.
    func testDrawCaptionsAndTheAgentsName() throws {
        guard let folder else { throw XCTSkip("HG_PICTURES is not set") }
        let size = Self.area.size, captions = CALayer(), names = CALayer()
        for (column, ground) in Ground.allCases.enumerated() {
            for (row, onLight) in [true, false].enumerated() {
                let cell = cell(ground, at: CGPoint(x: CGFloat(column) * size.width, y: CGFloat(row) * size.height))
                cell.addSublayer(OverlayDrawing.makeLayer(for: try plan(.arrow, style(), step: 1), scale: 4, animated: false, onLight: onLight))
                captions.addSublayer(cell)
            }
        }
        try save(render(captions, size: CGSize(width: size.width * 4, height: size.height * 2), at: CACurrentMediaTime(), scale: 2.4), folder, "captions")
        for (column, kind) in [Annotation.Kind.box, .circle, .highlight, .arrow].enumerated() {
            for (row, ground) in [Ground.white, .gray].enumerated() {
                let cell = cell(ground, at: CGPoint(x: CGFloat(column) * size.width, y: CGFloat(row) * size.height), targets: [CGRect(x: 80, y: 62, width: 84, height: 28)])
                let mark = try plan(kind, style(), at: CGRect(x: 80, y: 62, width: 84, height: 28), in: CGRect(x: -400, y: -400, width: 1200, height: 1000))
                let badge = CALayer(), name = OverlayDrawing.buildCursorBadge(in: badge, scale: 2)
                badge.position = CGPoint(x: 122, y: 76)
                name.frame.origin = OverlayDrawing.cursorNamePlace(at: badge.position, size: name.bounds.size, among: [mark], in: CGRect(x: -400, y: -400, width: 1200, height: 1000))
                cell.addSublayer(OverlayDrawing.makeLayer(for: mark, scale: 2, animated: false, onLight: ground == .white))
                cell.addSublayer(badge)
                names.addSublayer(cell)
            }
        }
        try save(render(names, size: CGSize(width: size.width * 4, height: size.height * 2), at: CACurrentMediaTime()), folder, "cursor-names")
    }

    func testDrawRemovalFrames() throws {
        guard let folder else { throw XCTSkip("HG_PICTURES is not set") }
        let size = Self.area.size
        let strip = NSImage(size: CGSize(width: size.width * 5, height: size.height * 2))
        for (column, time) in [0.03, 0.06, 0.1, 0.14, 0.18].enumerated() {
            let sheet = CALayer()
            var marks: [CALayer] = []
            for (row, kind) in [Annotation.Kind.arrow, .circle].enumerated() {
                let cell = cell(.busy, at: CGPoint(x: 0, y: CGFloat(row) * size.height))
                marks.append(OverlayDrawing.makeLayer(for: try plan(kind, style(row == 0 ? .pen : .gradient)), scale: 2, animated: row == 0))
                cell.addSublayer(marks[row])
                sheet.addSublayer(cell)
            }
            let start = CACurrentMediaTime()
            marks.forEach { OverlayDrawing.fadeOut($0, duration: 0.19) }
            let whole = CGSize(width: size.width, height: strip.size.height), frame = NSImage(size: whole)
            // The first mark is taken away while it still draws itself.
            frame.addRepresentation(try render(sheet, size: whole, at: start + time))
            strip.lockFocus()
            frame.draw(in: CGRect(origin: CGPoint(x: CGFloat(column) * size.width, y: 0), size: whole))
            strip.unlockFocus()
        }
        try save(XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(strip.tiffRepresentation))), folder, "removal")
    }

    func testDrawMotionFrames() throws {
        guard let folder else { throw XCTSkip("HG_PICTURES is not set") }
        let kinds: [Annotation.Kind] = [.arrow, .arrow, .circle, .circle, .box, .highlight, .note], size = Self.area.size
        let times = [0.03, 0.08, 0.13, 0.18, 0.24, 0.32, 0.45, 0.8]
        for motion in AppearanceStyle.Motion.allCases {
            let strip = NSImage(size: CGSize(width: size.width * CGFloat(times.count), height: size.height * CGFloat(kinds.count)))
            for (column, time) in times.enumerated() {
                let sheet = CALayer()
                                for (row, kind) in kinds.enumerated() {
                    let cell = cell(row % 2 == 0 ? .black : .white, at: CGPoint(x: 0, y: CGFloat(row) * size.height))
                    cell.addSublayer(OverlayDrawing.makeLayer(for: try plan(kind, style(motion: motion)), scale: 2, animated: true))
                    sheet.addSublayer(cell)
                }
                let whole = CGSize(width: size.width, height: strip.size.height)
                let frame = NSImage(size: whole)
                frame.addRepresentation(try render(sheet, size: whole, at: CACurrentMediaTime() + time))
                strip.lockFocus()
                frame.draw(in: CGRect(origin: CGPoint(x: CGFloat(column) * size.width, y: 0), size: whole))
                strip.unlockFocus()
            }
            try save(XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(strip.tiffRepresentation))), folder, "motion-\(motion.rawValue)")
        }
    }
}
