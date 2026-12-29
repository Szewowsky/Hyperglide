import AppKit
import QuartzCore
import GlideCore

/// The colors of one mark. The overlay cannot see what is under it, but in a light appearance most windows are light, so
/// that decides which end of the palette it writes in. The soft halo keeps either one readable on the opposite, too.
struct OverlayInk {
    /// The line, the arrowhead and a step's number.
    let line: NSColor
    /// Where a gradient line starts.
    let tail: NSColor
    let spark: NSColor
    /// The light around a glowing line.
    let glow: NSColor
    let marker: NSColor
    /// Behind a caption, and the tint of every shadow.
    let plate: NSColor
    let shadow: NSColor
    /// How much the shadow has to help: little for a middle shade, a lot for a very light or a very dark one.
    let shadowOpacity: Float

    let caption: NSColor
    /// Around a caption without a plate.
    let captionHalo: NSColor

    /// What the marks are most likely over.
    @MainActor static var isOnLight: Bool { !NSApplication.shared.effectiveAppearance.uiIsDark }

    /// `hasPlate`: the captions stand on their own dark plate, so only the line depends on what is around.
    init(look: AppearanceStyle, color explicit: NSColor? = nil, onLight: Bool = true, hasPlate: Bool = false) {
        var colors = look.colors
        let given = explicit?.usingColorSpace(.sRGB).map { HexColor(red: $0.redComponent, green: $0.greenComponent, blue: $0.blueComponent) }
        if let given {
            var own = look
            own.palette = .custom
            own.customHex = given.hex
            colors = own.colors
        }
        let line = given ?? Self.lineColor(colors, onLight: onLight)
        self.line = explicit ?? NSColor(line)
        tail = NSColor(given == nil ? colors.violet.mixed(with: colors.soft, by: 0.25) : line.mixed(with: colors.dark, by: 0.45))
        spark = NSColor(colors.spark)
        glow = NSColor(given ?? colors.soft)
        marker = NSColor(given ?? colors.soft.mixed(with: colors.main, by: 0.5)).withAlphaComponent(0.3)
        plate = Self.plate(colors)
        let brightness = line.luminance
        shadow = brightness < 0.06 ? .white : plate
        shadowOpacity = brightness < 0.06 ? 0.9 : Float(min(max(0.55 + (brightness - 0.3) * 1.6, 0.55), 0.95))
        caption = onLight && !hasPlate ? NSColor(HexColor(0x0e131b)) : .white
        captionHalo = onLight && !hasPlate ? .white : plate
    }

    /// The palette's deep shade, nearly black.
    static func plate(_ colors: PaletteColors) -> NSColor { NSColor(colors.deep.mixed(with: HexColor(0x06080e), by: 0.84)) }

    private static func lineColor(_ colors: PaletteColors, onLight: Bool) -> HexColor {
        // A gray in the middle would drown in a gray window: graphite writes in white, like the captions.
        guard colors.main.oklch.chroma > 0.04 else { return colors.light.mixed(with: colors.soft, by: 0.45) }
        // On white at least 3:1. In a dark appearance brighter, but not so bright that a white page would swallow it.
        func reads(_ color: HexColor) -> Bool { color.luminance <= (onLight ? 0.3 : 0.5) }
        var color = onLight ? colors.soft : colors.light.mixed(with: colors.soft, by: 0.45)
        for end in [colors.main, colors.deep] {
            for _ in 0..<8 where !reads(color) { color = color.mixed(with: end, by: 0.2) }
        }
        return color
    }
}

/// How the marks move. Every curve is sampled once into a Core Animation keyframe track, so nothing runs in the app while
/// a mark draws itself and nothing is left running after.
struct OverlayMotion {
    let kind: AppearanceStyle.Motion
    /// In `CACurrentMediaTime`.
    let start: CFTimeInterval

    private var bounce: Double { kind == .springy ? 0.42 : 0.86 }
    private var period: Double { kind == .springy ? 0.36 : 0.28 }

    static func pen(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        return 0.25 * t * t * (3 - 2 * t) + 0.75 * (1 - pow(1 - t, 3))
    }

    static func spring(_ t: Double, period: Double, damping: Double) -> Double {
        guard t > 0 else { return 0 }
        let w = 2 * Double.pi / period, q = w * (1 - damping * damping).squareRoot()
        return 1 - exp(-damping * w * t) * (cos(q * t) + damping * w / q * sin(q * t))
    }

    /// How long a line of `length` points takes to draw.
    static func duration(ofLine length: CGFloat) -> Double { 0.22 + min(0.1, Double(length) / 1000) }
    static func duration(ofCaption text: String) -> Double { min(0.26, Double(text.count) / 95) }

    func animate(_ layer: CALayer, _ keyPath: String, after delay: Double, for duration: Double, _ value: (Double) -> Any) {
        let track = CAKeyframeAnimation(keyPath: keyPath)
        let steps = max(8, Int(duration * 60))
        track.values = (0...steps).map { value(Double($0) / Double(steps)) }
        track.duration = duration
        track.beginTime = start + delay
        track.fillMode = .backwards
        layer.add(track, forKey: keyPath)
    }

    func draw(_ shape: CAShapeLayer, after delay: Double, for duration: Double) {
        animate(shape, "strokeEnd", after: delay, for: duration) { Self.pen($0) }
    }

    func pop(_ layer: CALayer, after delay: Double) {
        animate(layer, "transform.scale", after: delay, for: 0.42) { max(0.01, Self.spring($0 * 0.42, period: period * 0.75, damping: bounce)) }
        animate(layer, "opacity", after: delay, for: 0.05) { $0 }
    }

    /// In from `offset` to its place, with the family's spring.
    func settle(_ layer: CALayer, from offset: CGVector, after delay: Double = 0) {
        func progress(_ t: Double) -> Double { Self.spring(t * 0.5, period: period, damping: bounce) }
        animate(layer, "transform", after: delay, for: 0.5) {
            let left = CGFloat(1 - progress($0))
            return CATransform3DMakeTranslation(offset.dx * left, offset.dy * left, 0)
        }
        animate(layer, "opacity", after: delay, for: 0.5) { min(1, max(0, progress($0) * 1.5)) }
    }

    func fadeIn(_ layer: CALayer, after delay: Double = 0, for duration: Double = 0.09) {
        animate(layer, "opacity", after: delay, for: duration) { $0 }
    }
}

/// Builds the layers of one line in a line style.
@MainActor
struct OverlayPen {
    let ink: OverlayInk
    let style: AppearanceStyle.Line
    let width: CGFloat
    let scale: CGFloat
    /// nil draws the finished mark.
    let motion: OverlayMotion?
    let delay: Double

    /// What a removed mark wipes away from its beginning.
    static let lineName = "line"

    /// A group whose content throws the mark's soft shadow.
    func sheet() -> CALayer {
        let sheet = CALayer()
        sheet.shadowColor = ink.shadow.cgColor
        sheet.shadowOpacity = ink.shadowOpacity
        sheet.shadowRadius = 2.2
        sheet.shadowOffset = .zero
        return sheet
    }

    /// The line in its style; without `blend` one color and one width, for a line too short to change along its way. With `duration` it draws itself from its first point.
    func line(_ points: [CGPoint], color: NSColor? = nil, blend: Bool = true, duration: Double?) -> [CALayer] {
        guard points.count > 1 else { return [] }
        let color = color ?? ink.line
        let path = OverlayShapes.path([style == .sketch ? OverlayShapes.wobbled(points) : points])
        func stroke(_ color: NSColor, _ width: CGFloat, along path: CGPath) -> CAShapeLayer {
            let shape = CAShapeLayer()
            shape.name = Self.lineName
            shape.path = path
            shape.fillColor = nil
            shape.strokeColor = color.cgColor
            shape.lineWidth = width
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.contentsScale = scale
            if let motion, let duration { motion.draw(shape, after: delay, for: duration) }
            return shape
        }
        func stroke(_ color: NSColor, _ width: CGFloat) -> CAShapeLayer { stroke(color, width, along: path) }
        switch style {
        case .clean:
            return [stroke(color, width)]
        case .sketch:
            // Gone over twice, the way a hand does it: the two part along the way and meet at the end.
            let again = OverlayShapes.path([OverlayShapes.wobbled(points, by: OverlayShapes.tremble(points.count) * 1.3, pass: 1)])
            return [stroke(color.withAlphaComponent(color.alphaComponent * 0.6), width * 0.6, along: again), stroke(color, width * 0.85)]
        case .glow:
            return glowing(stroke(color, width), stroke(core, width * 0.5))
        case .gradient where blend:
            let area = path.boundingBoxOfPath.insetBy(dx: -width * 2, dy: -width * 2)
            let first = points[0], last = points[points.count - 1]
            let closed = hypot(first.x - last.x, first.y - last.y) < 30
            func unit(_ point: CGPoint) -> CGPoint { CGPoint(x: (point.x - area.minX) / area.width, y: (point.y - area.minY) / area.height) }
            let gradient = CAGradientLayer()
            gradient.frame = area
            gradient.colors = (closed ? [ink.line, ink.tail] : [ink.tail, ink.line]).map(\.cgColor)
            gradient.startPoint = closed ? .zero : unit(first)
            gradient.endPoint = closed ? CGPoint(x: 1, y: 1) : unit(last)
            let mask = stroke(.black, width)
            mask.frame = CGRect(x: -area.minX, y: -area.minY, width: 0, height: 0)
            gradient.mask = mask
            return [gradient]
        case .gradient:
            return [stroke(color, width)]
        case .pen:
            let shape = CAShapeLayer()
            shape.path = OverlayShapes.penOutline(points, width: width)
            shape.fillColor = color.cgColor
            shape.contentsScale = scale
            // An outline cannot draw itself: a mask along the middle of the stroke uncovers it.
            if motion != nil, duration != nil { shape.mask = stroke(.black, width * 2 + 4) }
            return [shape]
        }
    }

    /// The small open head, its tip at `tip`.
    func head(at tip: CGPoint, angle: CGFloat, after delay: Double) -> CALayer {
        let length = Self.headLength(width)
        var path: CGPath = CGMutablePath()
        let ends = [CGPoint(x: -length * 0.82, y: -length * 0.62), CGPoint(x: -length * 0.82, y: length * 0.62)]
        switch style {
        case .clean, .gradient, .glow:
            let chevron = CGMutablePath()
            chevron.addLines(between: [ends[0], .zero, ends[1]])
            path = chevron
        case .sketch:
            // Two strokes, the first one a little past the tip.
            let strokes = CGMutablePath()
            strokes.addLines(between: [CGPoint(x: -length * 0.95, y: -length * 0.56), CGPoint(x: length * 0.1, y: length * 0.07)])
            strokes.addLines(between: [CGPoint(x: length * 0.04, y: -length * 0.04), CGPoint(x: -length * 0.74, y: length * 0.72)])
            path = strokes
        case .pen:
            // Full at the tip, thin where the pen leaves the paper.
            for end in ends {
                let nx = -end.y / hypot(end.x, end.y), ny = end.x / hypot(end.x, end.y), full = width * 0.68, thin = width * 0.2
                let barb = CGMutablePath()
                barb.addLines(between: [CGPoint(x: nx * full, y: ny * full), CGPoint(x: end.x * 1.12 + nx * thin, y: end.y * 1.12 + ny * thin),
                                        CGPoint(x: end.x * 1.12 - nx * thin, y: end.y * 1.12 - ny * thin), CGPoint(x: -nx * full, y: -ny * full)])
                barb.closeSubpath()
                path = path.union(barb)
            }
            path = path.union(CGPath(ellipseIn: CGRect(x: -width * 0.68, y: -width * 0.68, width: width * 1.36, height: width * 1.36), transform: nil))
        }
        var turn = CGAffineTransform(rotationAngle: angle)
        func stroke(_ color: NSColor, _ width: CGFloat) -> CAShapeLayer {
            let shape = CAShapeLayer()
            shape.path = path.copy(using: &turn)
            shape.fillColor = style == .pen ? color.cgColor : nil
            shape.strokeColor = style == .pen ? nil : color.cgColor
            shape.lineWidth = width
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.contentsScale = scale
            return shape
        }
        let head = CALayer()
        head.position = tip
        let layers = style == .glow ? glowing(stroke(ink.line, width), stroke(core, width * 0.5)) : [stroke(ink.line, width)]
        layers.forEach(head.addSublayer)
        motion?.pop(head, after: self.delay + delay)
        return head
    }

    static func headLength(_ width: CGFloat) -> CGFloat { 6.2 + 1.15 * width }

    private var core: NSColor { ink.line.blended(withFraction: 0.75, of: ink.spark) ?? ink.spark }

    private func glowing(_ line: CAShapeLayer, _ core: CAShapeLayer) -> [CALayer] {
        line.shadowColor = ink.glow.cgColor
        line.shadowOpacity = 1
        line.shadowRadius = 3.5
        line.shadowOffset = .zero
        return [line, core]
    }

    /// A bright comet along the line while it is drawn; it lets go once the line is there.
    func comet(_ points: [CGPoint], duration: Double) -> CALayer? {
        guard let motion, points.count > 6 else { return nil }
        let path = OverlayShapes.path([style == .sketch ? OverlayShapes.wobbled(points) : points])
        let tail = min(0.6, 65 / (CGFloat(points.count) * OverlayShapes.step))
        let comet = CALayer()
        comet.shadowColor = ink.glow.cgColor
        comet.shadowOpacity = 1
        comet.shadowRadius = 4
        comet.shadowOffset = .zero
        let parts = 8
        for part in 1...parts {
            let near = CGFloat(part) / CGFloat(parts)
            let shape = CAShapeLayer()
            shape.path = path
            shape.fillColor = nil
            shape.strokeColor = (ink.line.blended(withFraction: 0.35 + 0.65 * near, of: ink.spark) ?? ink.spark)
                .withAlphaComponent(0.25 + 0.75 * near * near).cgColor
            shape.lineWidth = width * 0.7 + 2.6 * near
            shape.lineCap = .round
            shape.contentsScale = scale
            shape.strokeStart = 1 - tail * (1 - near + 1 / CGFloat(parts))
            // Up to the head, so the thinner parts lie under the brighter ones.
            motion.animate(shape, "strokeStart", after: delay, for: duration) {
                max(0, OverlayMotion.pen($0) - Double(tail * (1 - near + 1 / CGFloat(parts))))
            }
            motion.animate(shape, "strokeEnd", after: delay, for: duration) { OverlayMotion.pen($0) }
            comet.addSublayer(shape)
        }
        comet.opacity = 0
        motion.animate(comet, "opacity", after: delay, for: duration * 0.9 + 0.18) { t in
            1 - min(1, max(0, (t * (duration * 0.9 + 0.18) - duration * 0.9) / 0.18))
        }
        return comet
    }
}
