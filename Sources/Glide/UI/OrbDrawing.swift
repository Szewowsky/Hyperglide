import SwiftUI
import GlideCore

/// Draws one pose of the orb. It knows nothing about time or states: the pose says it all.
struct OrbDrawing {
    var pose: OrbPose
    var colors: PaletteColors
    var shape: AppearanceStyle.OrbShape = .ball
    /// The ball's diameter in points.
    var size: CGFloat
    /// Whether what lies under the orb is dark. Only the outline and the viewfinder corners depend on it.
    var onDark = true

    /// Room to leave on every side of the size x size frame for the shadow, the viewfinder corners, the drop's orbit,
    /// the open clasp and a hop.
    static func margin(size: CGFloat) -> CGFloat { (size * 0.46).rounded(.up) }

    private static let ink = HexColor(0x0a0d17)
    private var hasPlate: Bool { shape == .ball || shape == .tile }
    /// Points per unit of the logo's grid.
    private var unit: CGFloat { size / 2 / (hasPlate ? OrbLogo.plateRadius : OrbLogo.radius + 8) }
    /// How far each half of the open clasp stands from the middle.
    private var spread: CGFloat { pose.open * size * 0.27 }

    func draw(in context: GraphicsContext, center: CGPoint) {
        var body = context
        body.translateBy(x: center.x, y: center.y + size / 2 + pose.lift * size)
        body.rotate(by: .degrees(pose.tilt))
        body.scaleBy(x: pose.stretchX * pose.scale, y: pose.stretchY * pose.scale)
        body.translateBy(x: 0, y: -size / 2)
        drawPlate(in: body)
        if shape == .outline { drawOutline(in: body) } else { drawRibbons(in: body) }
        drawClaspLine(in: body)

        var still = context
        still.translateBy(x: center.x, y: center.y)
        drawCorners(in: still)
        drawSigns(in: still)
    }

    // MARK: Plate

    private func drawPlate(in context: GraphicsContext) {
        // An open clasp needs something to hold its sign, whatever the shape.
        let strength = hasPlate ? 1 : min(1, max(0, pose.open * 1.4))
        guard strength > 0.01 else { return drawDroplet(in: context) }
        var context = context
        context.opacity *= strength
        let half = size / 2, path: Path
        if shape == .tile {
            path = Path(roundedRect: CGRect(x: -half - spread, y: -half, width: size + 2 * spread, height: size),
                        cornerRadius: size * 0.27, style: .continuous)
        } else if spread > 0.05 {
            path = Path(roundedRect: CGRect(x: -half - spread, y: -half, width: size + 2 * spread, height: size), cornerRadius: half)
        } else if pose.liquid > 0.001 {
            path = Path { path in
                for step in 0..<72 {
                    let angle = Double(step) / 72 * 2 * .pi, reach = half * (1 + pose.swell(at: angle))
                    let point = CGPoint(x: cos(angle) * reach, y: sin(angle) * reach)
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.closeSubpath()
            }
        } else {
            path = Path(ellipseIn: CGRect(x: -half, y: -half, width: size, height: size))
        }

        if shape == .tile || spread > 0.05 {
            let look = Self.shadow(onDark: onDark)
            var shadow = context
            shadow.addFilter(.shadow(color: .black.opacity(look.opacity), radius: size * look.radius, y: size * look.offset, options: .shadowOnly))
            shadow.fill(path, with: .color(.black))
        } else {
            // The same blur, worked out ahead: a filter on every frame costs far more than a gradient.
            let reach = half + size * 0.36, y = size * Self.shadow(onDark: onDark).offset
            context.fill(Path(ellipseIn: CGRect(x: -reach, y: -reach + y, width: 2 * reach, height: 2 * reach)),
                         with: .radialGradient(onDark ? Self.ballShadowOnDark : Self.ballShadowOnLight, center: CGPoint(x: 0, y: y), startRadius: 0, endRadius: reach))
        }
        // The droplet comes out from behind the ball, over its shadow.
        drawDroplet(in: context)
        context.fill(path, with: .color(Color(colors.deep.mixed(with: HexColor(0x06080e), by: 0.84))))
        context.stroke(path, with: .color(.white.opacity(0.24)), lineWidth: 0.8)
    }

    /// In fractions of the diameter. A light window needs far less of it.
    private static func shadow(onDark: Bool) -> (opacity: Double, radius: Double, offset: Double) {
        onDark ? (0.47, 0.13, 0.07) : (0.28, 0.11, 0.05)
    }

    private static let ballShadowOnDark = ballShadow(shadow(onDark: true)), ballShadowOnLight = ballShadow(shadow(onDark: false))

    private static func ballShadow(_ look: (opacity: Double, radius: Double, offset: Double)) -> Gradient {
        let edge = 0.5, sigma = look.radius, reach = 0.86
        return Gradient(stops: (0...24).map { step in
            let place = Double(step) / 24
            let shade = look.opacity * 0.5 * erfc((place * reach - edge) / (sigma * 2.squareRoot()))
            return .init(color: .black.opacity(step == 24 ? 0 : shade), location: place)
        })
    }

    // MARK: Logo

    /// From the logo's grid to points around the orb's center, bent by the pose.
    func place(_ x: Double, _ y: Double, side: Double? = nil) -> CGPoint {
        let dx = x - OrbLogo.center.x, dy = y + hump(x, y) - OrbLogo.center.y
        let a = dx / OrbLogo.radius, b = (y - OrbLogo.center.y) / OrbLogo.radius
        let bulge = max(0, 1 - (a * a + b * b))
        let swell = pose.liquid > 0.001 ? 1 + pose.swell(at: atan2(b, a)) * (1 - bulge) : 1
        let apart = spread > 0.01 ? spread * (side ?? min(max(dx / 220, -1), 1)) : 0
        return CGPoint(x: (dx + pose.turnX * 88 * bulge) * unit * swell + apart, y: (dy + pose.turnY * 88 * bulge) * unit * swell)
    }

    /// The crossbar's hump, flattened from the logo and raised again where and as high as the pose wants it. It fades out
    /// slowly upward, so the ribbons above it never fold, and toward the crescents, which stand still.
    private func hump(_ x: Double, _ y: Double) -> Double {
        guard y > 180, y < 715 else { return 0 }
        let window = Self.ease(180, 430, y) * (1 - Self.ease(610, 715, y))
            * Self.ease(0, 70, x - OrbLogo.innerEdge(OrbLogo.leftInner, at: y)) * Self.ease(0, 70, OrbLogo.innerEdge(OrbLogo.rightInner, at: y) - x)
        let own = (x - 512) / 104, moved = (x - 512 - pose.shift) / 104
        return 118 * (exp(-own * own) - pose.crest * exp(-moved * moved)) * window
    }

    private static func ease(_ from: Double, _ to: Double, _ x: Double) -> Double {
        let t = min(max((x - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func outline(_ points: [OrbLogo.Point], side: Double? = nil) -> Path {
        Path { path in
            path.addLines(points.map { place($0.x, $0.y, side: side) })
            path.closeSubpath()
        }
    }

    private func gradient(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, side: Double? = nil,
                          _ stops: [(Double, HexColor)]) -> GraphicsContext.Shading {
        .linearGradient(Gradient(stops: stops.map { .init(color: Color($0.1), location: $0.0) }), startPoint: place(x0, y0, side: side), endPoint: place(x1, y1, side: side))
    }

    private func drawRibbons(in context: GraphicsContext) {
        let c = colors, rim = Color(Self.ink)
        var outer = context
        outer.opacity *= 1 - pose.dim * 0.55

        // An open clasp keeps only its two brackets.
        let inside = 1 - min(max(pose.open * 1.7, 0), 1)
        if inside > 0.004 {
            var inner = outer
            inner.opacity *= inside
            let night = HexColor(0x02101c)
            inner.fill(outline(OrbLogo.upperLeft), with: gradient(420, 120, 255, 585, [
                (0, c.light.mixed(with: night, by: 0.5)), (0.42, c.soft.mixed(with: night, by: 0.22)), (1, c.main.mixed(with: c.deep, by: 0.28))]))
            inner.fill(outline(OrbLogo.upperRight), with: gradient(600, 130, 770, 550, [
                (0, c.soft), (0.12, c.main), (0.62, c.main.mixed(with: c.deep, by: 0.5)), (1, c.deep)]))
            inner.fill(outline(OrbLogo.lower), with: gradient(170, 800, 780, 690, [
                (0, c.main.mixed(with: c.deep, by: 0.25)), (0.3, c.main), (0.55, c.main.mixed(with: c.violet, by: 0.5)), (0.8, c.violet), (1, c.deep)]))
            drawCrossbar(in: inner, with: crossbarShading, rim: rim)
        }

        let line = max(0.55, size * 0.016)
        let left = outline(OrbLogo.leftCrescent, side: -1), right = outline(OrbLogo.rightCrescent, side: 1)
        outer.fill(left, with: gradient(400, 110, 110, 780, side: -1, [
            (0, c.light), (0.42, c.light.mixed(with: c.soft, by: 0.22)), (0.62, c.soft), (1, c.soft.mixed(with: c.main, by: 0.35))]))
        outer.stroke(left, with: .color(rim), style: StrokeStyle(lineWidth: line, lineJoin: .round))
        outer.fill(right, with: gradient(850, 270, 620, 960, side: 1, [
            (0, c.soft), (0.12, c.soft.mixed(with: c.main, by: 0.45)), (0.42, c.main.mixed(with: c.violet, by: 0.72)), (0.66, c.dark),
            (1, c.dark.mixed(with: c.violet, by: 0.2))]))
        outer.stroke(right, with: .color(rim), style: StrokeStyle(lineWidth: line, lineJoin: .round))
    }

    /// The one spark sits on the hump and travels with it.
    private var crossbarShading: GraphicsContext.Shading {
        let c = colors, crest = min(max((512 + pose.shift - 151) / 652, 0.24), 0.86)
        let before = min(0.36, crest - 0.1), after = max(0.86, crest + 0.12)
        return gradient(151, 600, 803, 600, [
            (0, c.main), (min(0.16, before - 0.04), c.light.mixed(with: c.soft, by: 0.35)), (before, c.light),
            (crest - 0.09, c.soft.mixed(with: c.light, by: 0.7)), (crest, c.soft.mixed(with: c.spark, by: min(max(pose.spark, 0), 1))),
            (crest + 0.1, c.soft), (after, c.main.mixed(with: c.spark, by: 0.22)), (1, c.main.mixed(with: c.deep, by: 0.6))])
    }

    private func drawCrossbar(in context: GraphicsContext, with shading: GraphicsContext.Shading, rim: Color?) {
        let gap = max(0, pose.gap)
        let pieces: [[OrbLogo.Point]]
        if gap < 0.02 {
            pieces = [OrbLogo.crossbar]
        } else {
            pieces = [OrbLogo.crossbar.filter { $0.x <= 512 }.map { .init(min($0.x, 512 - gap * 46), $0.y - gap * 26) },
                      OrbLogo.crossbar.filter { $0.x >= 512 }.map { .init(max($0.x, 512 + gap * 46), $0.y + gap * 42) }]
        }
        for piece in pieces {
            let path = outline(piece)
            context.fill(path, with: shading)
            if let rim { context.stroke(path, with: .color(rim), style: StrokeStyle(lineWidth: max(0.5, size * 0.012), lineJoin: .round)) }
        }
    }

    private func drawOutline(in context: GraphicsContext) {
        var context = context
        context.opacity *= 1 - pose.dim * 0.55
        let line = max(1.3, size * 0.034), open = pose.open > 0.01
        let color: Color = onDark || open ? .white : Color(Self.ink)
        let inside = 1 - min(max(pose.open * 1.7, 0), 1)
        let parts: [([OrbLogo.Point], Double?, Double)] = [(OrbLogo.leftCrescent, -1, 1), (OrbLogo.rightCrescent, 1, 1),
                                                           (OrbLogo.lower, nil, inside), (OrbLogo.upperRight, nil, inside)]
        for (points, side, strength) in parts where strength > 0.004 {
            var part = context
            part.opacity *= strength
            part.stroke(outline(points, side: side), with: .color(color), style: StrokeStyle(lineWidth: line, lineJoin: .round))
        }
        guard inside > 0.004 else { return }
        context.opacity *= inside
        drawCrossbar(in: context, with: .color(Color(onDark ? colors.soft : colors.main)), rim: nil)
    }

    // MARK: Parts of single orbs

    private func drawDroplet(in context: GraphicsContext) {
        guard pose.droplet > OrbPose.faintest else { return }
        let away = size * (0.34 + 0.28 * pose.droplet), radius = max(2.6, size * 0.092) * min(1, pose.droplet * 1.3)
        let center = CGPoint(x: cos(pose.orbit) * away, y: sin(pose.orbit) * away)
        let drop = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
        context.fill(drop, with: .color(Color(colors.light)))
        context.stroke(drop, with: .color(Color(HexColor(0x05070d)).opacity(0.5)), lineWidth: 0.9)
        let glint = radius * 0.32
        context.fill(Path(ellipseIn: CGRect(x: center.x - radius * 0.3 - glint, y: center.y - radius * 0.35 - glint, width: 2 * glint, height: 2 * glint)),
                     with: .color(.white))
    }

    private func drawCorners(in context: GraphicsContext) {
        guard pose.corners > OrbPose.faintest else { return }
        let reach = size * (pose.reach + pose.level * 0.1), length = min(max(reach * 0.54, 5), 13), bend = min(5, length * 0.6)
        let line = min(max(size * 0.048, 1.7), 3.2)
        let halo = onDark ? Color(HexColor(0x05070d)).opacity(0.56) : Color.white.opacity(0.82)
        let color = Color(onDark ? colors.light : colors.main)
        for (index, (x, y)) in [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)].enumerated() {
            // Thinking: a light runs around the four corners.
            let glow = max(0, cos(pose.phase * 2.6 - Double(index) * .pi / 2))
            var corner = context
            corner.opacity *= min(pose.corners, 1) * (1 - pose.chase * 0.72 * (1 - glow * glow))
            corner.translateBy(x: x * reach, y: y * reach)
            let path = Path { path in
                path.move(to: CGPoint(x: -x * length, y: 0))
                path.addLine(to: CGPoint(x: -x * bend, y: 0))
                path.addQuadCurve(to: CGPoint(x: 0, y: -y * bend), control: .zero)
                path.addLine(to: CGPoint(x: 0, y: -y * length))
            }
            corner.stroke(path, with: .color(halo), style: StrokeStyle(lineWidth: line + 1.8, lineCap: .round, lineJoin: .round))
            corner.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
        }
    }

    /// The crossbar of an open clasp: a thin line under its sign.
    private func drawClaspLine(in context: GraphicsContext) {
        let strength = pose.line * Self.ease(0.45, 1, pose.open)
        guard strength > 0.01 else { return }
        let half = size * 0.08 + spread, y = size * 0.5 - max(4.5, size * 0.105) - size * 0.02
        func stretch(_ from: Double, _ to: Double) -> Path {
            Path { path in
                path.addLines((0...48).map { step in
                    let place = from + (to - from) * Double(step) / 48
                    let wave = pose.level * size * 0.085 * sin(place * .pi) * sin(place * 15 - pose.time * 9)
                    return CGPoint(x: -half + 2 * half * place, y: y + wave - abs(wave) * 0.25)
                })
            }
        }
        var context = context
        context.opacity *= strength
        let style = StrokeStyle(lineWidth: max(1.6, size * 0.045), lineCap: .round)
        let start = min(max(pose.lineStart, 0), 1), end = min(max(pose.lineEnd, 0), 1)
        if end - start < 0.98 { context.stroke(stretch(0, 1), with: .color(.white.opacity(0.18)), style: style) }
        let shading = GraphicsContext.Shading.linearGradient(Gradient(colors: [Color(colors.light), Color(colors.main.mixed(with: colors.violet, by: 0.4))]),
                                                             startPoint: CGPoint(x: -half, y: 0), endPoint: CGPoint(x: half, y: 0))
        if pose.gap > 0.02 {
            context.stroke(stretch(0, 0.5 - 0.14 * pose.gap), with: shading, style: style)
            context.stroke(stretch(0.5 + 0.14 * pose.gap, 1), with: shading, style: style)
        } else {
            context.stroke(stretch(start, end), with: shading, style: style)
        }
    }

    // MARK: Signs

    private func drawSigns(in context: GraphicsContext) {
        // The shrinking sign first, so that the new one grows over it.
        for sign in OrbSign.allCases.sorted(by: { pose.signs[$0.rawValue] < pose.signs[$1.rawValue] }) {
            let scale = pose.signs[sign.rawValue], opacity = pose.signOpacity[sign.rawValue]
            guard scale > OrbPose.faintest, opacity > OrbPose.faintest else { continue }
            // In a clasp the sign moves from the edge into the middle.
            let inside = sign == .muted || sign == .square ? 0 : min(max(pose.open, 0), 1)
            let radius = max(6.6, size * 0.185) * (1 + (sign == .warning ? 0.02 : 0.24) * inside)
            var badge = context
            badge.translateBy(x: size * (sign == .muted ? -0.37 : 0.37) * (1 - inside), y: size * (0.36 - 0.41 * inside))
            badge.scaleBy(x: scale, y: scale)
            badge.opacity *= opacity
            draw(sign, radius: radius, inside: inside, in: badge)
        }
    }

    private func draw(_ sign: OrbSign, radius r: CGFloat, inside: CGFloat, in context: GraphicsContext) {
        let edge = Color(Self.ink), line = max(1.6, r * 0.22)
        var plate = context
        // Inside a clasp only a question and a warning keep their plate: they wait for the user.
        let keepsPlate = sign == .question || sign == .warning
        if !keepsPlate { plate.opacity *= 1 - inside }
        var ink = Self.ink, iconSize = r * 1.42, iconY = CGFloat(0)
        switch sign {
        case .warning:
            let a = r * 1.22, red = Color(HexColor(0xff453a))
            let triangle = Path { path in
                path.addLines([CGPoint(x: 0, y: -a), CGPoint(x: a * 1.02, y: a * 0.74), CGPoint(x: -a * 1.02, y: a * 0.74)])
                path.closeSubpath()
            }
            plate.stroke(triangle, with: .color(edge), style: StrokeStyle(lineWidth: r * 0.62, lineJoin: .round))
            plate.stroke(triangle, with: .color(red), style: StrokeStyle(lineWidth: r * 0.26, lineJoin: .round))
            plate.fill(triangle, with: .color(red))
            ink = HexColor(0xffffff); iconY = r * 0.1
        case .square:
            let square = Path(roundedRect: CGRect(x: -r * 0.92, y: -r * 0.92, width: r * 1.84, height: r * 1.84), cornerRadius: r * 0.42)
            plate.stroke(square, with: .color(edge), lineWidth: line)
            plate.fill(square, with: .color(Color(HexColor(0xf2f4f8))))
            iconSize = r * 1.5
        default:
            let disc = Path(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
            plate.stroke(disc, with: .color(edge), lineWidth: line)
            plate.fill(disc, with: .color(sign == .question ? Color.uiNotice : Color(HexColor(0xf2f4f8))))
        }
        if !keepsPlate { ink = ink.mixed(with: HexColor(0xffffff), by: inside); iconSize *= 1 + 0.12 * inside }

        var icon = context
        icon.translateBy(x: -iconSize / 2, y: iconY - iconSize / 2)
        icon.scaleBy(x: iconSize / 16, y: iconSize / 16)
        let glyph = Self.glyph(sign), color = GraphicsContext.Shading.color(Color(ink))
        if sign == .square || sign == .pointer { icon.fill(glyph, with: color) }
        icon.stroke(glyph, with: color, style: StrokeStyle(lineWidth: sign == .dots ? 3.1 : iconSize < 11 ? 2.3 : 1.8, lineCap: .round, lineJoin: .round))
    }

    /// The signs on a 16 x 16 grid.
    private static func glyph(_ sign: OrbSign) -> Path { glyphs[sign]! }
    private static let glyphs = Dictionary(uniqueKeysWithValues: OrbSign.allCases.map { ($0, makeGlyph($0)) })

    private static func makeGlyph(_ sign: OrbSign) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        return Path { path in
            func line(_ points: CGPoint...) { path.addLines(points) }
            func dot(_ x: CGFloat, _ y: CGFloat) { line(point(x, y), point(x + 0.01, y)) }
            switch sign {
            case .microphone, .muted:
                path.addRoundedRect(in: CGRect(x: 5.7, y: 1.9, width: 4.6, height: 7.9), cornerSize: CGSize(width: 2.3, height: 2.3))
                path.move(to: point(12.3, 7.5))
                path.addArc(center: point(8, 7.5), radius: 4.3, startAngle: .zero, endAngle: .degrees(180), clockwise: false)
                line(point(8, 11.9), point(8, 14.2))
                if sign == .muted { line(point(2.2, 2.2), point(13.8, 13.8)) }
            case .dots: dot(3, 8); dot(8, 8); dot(13, 8)
            case .pointer: line(point(4, 3), point(12.6, 7.8), point(8.8, 8.9), point(7, 12.6)); path.closeSubpath()
            case .question:
                path.addArc(center: point(8, 5.7), radius: 2.6, startAngle: .degrees(180), endAngle: .degrees(422.4), clockwise: false)
                path.addCurve(to: point(8, 9.8), control1: point(8.4, 8.45), control2: point(8, 8.9))
                dot(8, 12.9)
            case .lines: line(point(3, 4.8), point(13, 4.8)); line(point(3, 8), point(13, 8)); line(point(3, 11.2), point(9, 11.2))
            case .check: line(point(3, 8.6), point(6.3, 11.8), point(13, 4.8))
            case .warning: line(point(8, 3), point(8, 9)); dot(8, 12.8)
            case .square: path.addRect(CGRect(x: 5.2, y: 5.2, width: 5.6, height: 5.6))
            }
        }
    }
}

/// The logo as points on a 1024 x 1024 grid: two crescents, three ribbons behind them and the crossbar.
enum OrbLogo {
    struct Point {
        var x, y: Double
        init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    }

    static let center = Point(503, 541)
    static let radius = 441.0
    /// The ball's radius on the same grid.
    static let plateRadius = 470.0

    static let leftCrescent = arc(-96.3, -217, 26) + leftEdge.reversed()
    static let upperLeft = leftEdge.filter { $0.y <= 560 } + lowered(barTop.filter { $0.x <= 330 }, by: 14)
        + smooth([(456, 112), (418, 155), (384, 225), (362, 310), (345, 430), (323, 560)]).reversed()
    static let upperRight = arc(-79.6, -40.3, 10) + rightEdgeTop + lowered(barTop.filter { $0.x >= 620 }.reversed(), by: 14)
        + smooth([(582, 108), (634, 160), (660, 225), (665, 300), (650, 410), (626, 506)]).reversed()
    static let lower = lowered(barBottom, by: -12) + rightEdgeBottom
        + smooth([(490, 973), (566, 895), (605, 800), (622, 730), (622, 662), (580, 607), (500, 583), (400, 602), (336, 650), (312, 730),
                  (306, 820), (328, 895), (385, 970)])
        + arc(105.4, 143, 9) + leftEdge.filter { $0.y >= 700 }.reversed()
    static let rightCrescent = rightEdgeBottom.reversed() + rightEdgeTop.reversed() + arc(-40.3, 91.7, 30)
    static let crossbar = barTop + barBottom.reversed()

    /// The crescents' inner edges, from the top down.
    static let leftInner = [(456.0, 112.0), (428, 130), (380, 172), (330, 245), (288, 328), (250, 415), (215, 505), (183, 600),
                            (151, 700), (137, 762), (145, 812)]
    static let rightInner = [(840.0, 255.0), (849, 320), (838, 410), (803, 514), (783, 576), (745, 690), (700, 790)]

    static func innerEdge(_ edge: [(Double, Double)], at y: Double) -> Double {
        guard let below = edge.firstIndex(where: { $0.1 >= y }) else { return edge[edge.count - 1].0 }
        guard below > 0 else { return edge[0].0 }
        let (a, b) = (edge[below - 1], edge[below])
        return a.0 + (b.0 - a.0) * (y - a.1) / (b.1 - a.1)
    }

    private static let leftEdge = smooth(leftInner)
    private static let barTop = smooth([(194, 556), (240, 569), (290, 571), (338, 556), (388, 515), (438, 467), (474, 444), (512, 437),
                                        (550, 447), (590, 476), (626, 506), (668, 539), (718, 557), (762, 548), (803, 514)])
    private static let barBottom = smooth([(151, 700), (175, 667), (210, 645), (250, 633), (300, 623), (340, 608), (385, 580), (430, 548),
                                           (470, 526), (510, 517), (555, 527), (600, 550), (650, 576), (700, 589), (745, 588), (783, 576)])
    private static let rightEdgeTop = smooth([(840, 255), (849, 320), (838, 410), (803, 514)])
    private static let rightEdgeBottom = smooth([(803, 514), (783, 576), (745, 690), (700, 790), (620, 895), (545, 955), (490, 973)])

    private static func lowered(_ points: [Point], by offset: Double) -> [Point] { points.map { Point($0.x, $0.y + offset) } }

    /// A stretch of the logo's slightly oval rim, in degrees.
    private static func arc(_ from: Double, _ to: Double, _ steps: Int) -> [Point] {
        (0...steps).map { step in
            let degrees = from + (to - from) * Double(step) / Double(steps), angle = degrees * .pi / 180
            let reach = radius + 6 * cos(2 * (degrees - 135) * .pi / 180)
            return Point(center.x + reach * cos(angle), center.y + reach * sin(angle))
        }
    }

    /// A Catmull-Rom curve through the points.
    private static func smooth(_ corners: [(Double, Double)]) -> [Point] {
        var result: [Point] = []
        for index in 0..<(corners.count - 1) {
            let b = corners[index], d = corners[index + 1]
            let a = index > 0 ? corners[index - 1] : b, e = index + 2 < corners.count ? corners[index + 2] : d
            func blend(_ a: Double, _ b: Double, _ d: Double, _ e: Double, _ t: Double) -> Double {
                0.5 * (2 * b + (d - a) * t + (2 * a - 5 * b + 4 * d - e) * t * t + (3 * b - a - 3 * d + e) * t * t * t)
            }
            for step in 0..<5 {
                let t = Double(step) / 5
                result.append(Point(blend(a.0, b.0, d.0, e.0, t), blend(a.1, b.1, d.1, e.1, t)))
            }
        }
        let last = corners[corners.count - 1]
        return result + [Point(last.0, last.1)]
    }
}

extension PaletteColors {
    func mixed(with other: PaletteColors, by amount: Double) -> PaletteColors {
        PaletteColors(light: light.mixed(with: other.light, by: amount), soft: soft.mixed(with: other.soft, by: amount),
                      main: main.mixed(with: other.main, by: amount), deep: deep.mixed(with: other.deep, by: amount),
                      violet: violet.mixed(with: other.violet, by: amount), dark: dark.mixed(with: other.dark, by: amount),
                      spark: spark.mixed(with: other.spark, by: amount))
    }
}
