import AppKit
import QuartzCore
import GlideCore

/// A resolved, screen-aware layout of one annotation in Quartz global coordinates.
///
/// Computed once per annotation (and again when displays change), then instantiated as
/// a layer tree on every overlay window whose screen it touches.
struct OverlayAnnotationPlan {
    enum Element {
        /// A line, optionally "drawn on" (strokeEnd 0 → 1) when it appears.
        case stroke(CGPath, width: CGFloat, drawOn: Bool)
        /// The open head at the end of an arrow, pointing along `angle`.
        case head(CGPoint, angle: CGFloat, width: CGFloat)
        /// The corners of a box, each its own line in the path.
        case corners(CGPath, width: CGFloat)
        /// A translucent marker over the target.
        case fill(CGPath)
        /// A single-line caption, with a dark plate or only a soft shadow.
        case pill(String, frame: CGRect)
        /// A wrapped text bubble (rounded rect that follows light / dark appearance).
        case bubble(String, frame: CGRect)
    }

    var kind: Annotation.Kind = .note
    var step: Int?
    var elements: [Element]
    /// The color given with the mark; without one the look decides.
    var color: NSColor?
    var look = AppearanceStore.current
    /// Everything drawn, in Quartz global points (used to pick which screens show it).
    var bounds: CGRect
}

/// Layout and layer construction for overlay drawings. All geometry is Quartz global
/// (origin top-left of the primary display, y down); the hosting container maps it to
/// each window.
@MainActor
enum OverlayDrawing {
    private static let labelMaxWidth: CGFloat = 260
    private static let noteMaxWidth: CGFloat = 320
    private static let notePadding = CGSize(width: 14, height: 11)
    private static let screenMargin: CGFloat = 8

    @MainActor
    private struct DrawingStyle {
        let labelFont: NSFont
        let noteFont: NSFont
        let strokeWidth: CGFloat
        /// Presentation mode always has one: a soft shadow alone does not survive a compressed, scaled-down recording.
        let hasPlate: Bool
        let captionPadding: CGSize
        /// From the caption's frame to the beginning of its arrow.
        let tailGap: CGFloat
        /// From the shape to its caption.
        let captionGap: CGFloat
        let plateShadowOpacity: Float
        let noteShadowOpacity: Float

        init(_ look: AppearanceStyle, presentationMode: Bool) {
            labelFont = .systemFont(ofSize: presentationMode ? 15 : 13.5, weight: .semibold)
            noteFont = .systemFont(ofSize: presentationMode ? 15 : 14, weight: .regular)
            strokeWidth = CGFloat(look.weight.width) + (presentationMode ? 1 : 0)
            hasPlate = look.captionPlate || presentationMode
            captionPadding = hasPlate ? CGSize(width: presentationMode ? 12 : 10, height: presentationMode ? 6 : 5)
                                      : CGSize(width: 2, height: 1)
            tailGap = presentationMode ? 9 : hasPlate ? 6 : 5
            captionGap = hasPlate ? 8 : 6
            plateShadowOpacity = presentationMode ? 0.28 : 0
            noteShadowOpacity = presentationMode ? 0.30 : 0.20
        }
    }

    // MARK: - Planning

    /// Lays out an annotation, or returns nil when it has nothing to anchor to. It keeps to `area`: the visible frame of
    /// the target's screen, unless given. `fullReach`: an arrow as long as on a screen, however small the area.
    static func plan(for annotation: ResolvedAnnotation, presentationMode: Bool = false, avoiding occupied: [CGRect] = [],
                     step: Int? = nil, look: AppearanceStyle = AppearanceStore.current,
                     in area: CGRect? = nil, fullReach: Bool = false) -> OverlayAnnotationPlan? {
        let style = DrawingStyle(look, presentationMode: presentationMode)
        let width = style.strokeWidth
        let label = annotation.label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (label?.isEmpty ?? true) ? nil : label
        // Captions are single-line; notes keep their line breaks.
        var caption = text?.replacingOccurrences(of: "\n", with: " ")
        if step != nil {
            caption = caption?.replacingOccurrences(
                of: #"(?i)^(?:krok\s+|step\s+)?\d{1,3}[.):]\s+(?=\S)"#, with: "", options: .regularExpression)
        }
        let anchor = annotation.rect ?? annotation.points.first.map {
            CGRect(x: $0.x - 20, y: $0.y - 20, width: 40, height: 40)
        }
        let captionSize = caption.map { pillSize(for: $0, step: step, style: style) }
        func screen(near point: CGPoint) -> CGRect { area ?? visibleFrame(near: point) }
        func captioned(_ shape: CGRect) -> [OverlayAnnotationPlan.Element] {
            guard let caption, let captionSize else { return [] }
            return [.pill(caption, frame: captionFrame(size: captionSize, by: shape, gap: style.captionGap,
                                                       in: screen(near: shape.center), avoiding: occupied))]
        }

        var elements: [OverlayAnnotationPlan.Element] = []
        switch annotation.kind {
        case .circle:
            guard let rect = anchor else { return nil }
            let loop = OverlayShapes.path([OverlayShapes.loop(around: rect)])
            elements = [.stroke(loop, width: width, drawOn: true)] + captioned(loop.boundingBoxOfPath)

        case .box:
            guard let rect = anchor else { return nil }
            let box = rect.insetBy(dx: -5, dy: -5)
            elements = [.corners(OverlayShapes.path(OverlayShapes.corners(of: box)), width: width)] + captioned(box)

        case .highlight:
            guard let rect = anchor else { return nil }
            let area = rect.insetBy(dx: -4, dy: -2)
            let radius = min(4, area.height / 2, area.width / 2)
            elements = [.fill(CGPath(roundedRect: area, cornerWidth: radius, cornerHeight: radius, transform: nil))] + captioned(area)

        case .arrow:
            guard let rect = anchor else { return nil }
            elements = arrowElements(pointingAt: rect, label: caption, size: captionSize ?? .zero, style: style,
                                     in: screen(near: rect.center), avoiding: occupied, fullReach: fullReach)

        case .note:
            let body = text ?? ""
            guard !body.isEmpty else { return nil }
            elements.append(.bubble(body, frame: noteFrame(text: body, near: annotation.rect, style: style, in: area)))

        case .path:
            let points = annotation.points
            guard points.count >= 2 else {
                // A single point degrades to a small circle so the drawing is still visible.
                guard let rect = anchor else { return nil }
                elements.append(.stroke(OverlayShapes.path([OverlayShapes.loop(around: rect.insetBy(dx: 5, dy: 5))]), width: width, drawOn: true))
                break
            }
            elements.append(.stroke(OverlayShapes.path([OverlayShapes.smoothed(points)]), width: width, drawOn: true))
            if let caption, let captionSize, let last = points.last {
                elements.append(.pill(caption, frame: clamp(CGRect(origin: CGPoint(x: last.x + 10, y: last.y + 8), size: captionSize),
                                                            into: screen(near: last))))
            }
        }

        let bounds = elements.reduce(CGRect.null) { acc, element in
            switch element {
            case let .stroke(path, width, _), let .corners(path, width):
                return acc.union(path.boundingBoxOfPath.insetBy(dx: -width * 2, dy: -width * 2))
            case let .head(tip, _, width):
                let reach = OverlayPen.headLength(width)
                return acc.union(CGRect(x: tip.x, y: tip.y, width: 0, height: 0).insetBy(dx: -reach, dy: -reach))
            case let .fill(path): return acc.union(path.boundingBoxOfPath)
            case let .pill(_, frame), let .bubble(_, frame): return acc.union(frame)
            }
        }
        guard !bounds.isNull else { return nil }
        return OverlayAnnotationPlan(kind: annotation.kind, step: step, elements: elements, color: annotation.color,
                                     look: look, bounds: bounds)
    }

    // MARK: - Hit testing

    /// Whether `point` (Quartz) is on the drawing: bubbles and pills by frame, circles, boxes and
    /// highlights by their bounds (with 8 pt of slack), arrows and paths along the stroke (18 pt wide).
    static func hitTest(_ plan: OverlayAnnotationPlan, _ point: CGPoint) -> Bool {
        for element in plan.elements {
            switch element {
            case let .pill(_, frame), let .bubble(_, frame):
                if frame.contains(point) { return true }
            case let .head(tip, _, width):
                if hypot(point.x - tip.x, point.y - tip.y) <= OverlayPen.headLength(width) + 2 { return true }
            case let .stroke(path, _, _), let .corners(path, _), let .fill(path):
                switch plan.kind {
                case .arrow, .path:
                    let band = path.copy(strokingWithWidth: 18, lineCap: .round, lineJoin: .round, miterLimit: 10)
                    if band.contains(point) { return true }
                case .circle, .box, .highlight, .note:
                    if path.boundingBoxOfPath.insetBy(dx: -8, dy: -8).contains(point) { return true }
                }
            }
        }
        return false
    }

    /// Where the remove button sits (Quartz center): the drawing's upper-left corner, kept 4 pt inside the
    /// visible frame with room for the 22 pt button.
    static func dismissAnchor(for plan: OverlayAnnotationPlan, visibleFrame: CGRect) -> CGPoint {
        let half: CGFloat = 11
        let inset: CGFloat = 4
        var point = CGPoint(x: plan.bounds.minX + 2, y: plan.bounds.minY + 2)
        let minX = visibleFrame.minX + inset + half, maxX = visibleFrame.maxX - inset - half
        let minY = visibleFrame.minY + inset + half, maxY = visibleFrame.maxY - inset - half
        if minX <= maxX { point.x = min(max(point.x, minX), maxX) }
        if minY <= maxY { point.y = min(max(point.y, minY), maxY) }
        return point
    }

    /// An arrow that leaves its caption level and meets the target's edge head-on. Of all sides the calmest one with room
    /// wins: on screen, clear of the other marks, below and to the left first.
    private static func arrowElements(pointingAt rect: CGRect, label: String?, size: CGSize, style: DrawingStyle,
                                      in screen: CGRect, avoiding occupied: [CGRect], fullReach: Bool) -> [OverlayAnnotationPlan.Element] {
        struct Candidate {
            var line: [CGPoint]
            var normal: CGVector
            var label: CGRect
            var cost: CGFloat
        }
        let usable = screen.insetBy(dx: margin(in: screen), dy: margin(in: screen))
        let side = min(usable.width, usable.height)
        // A small sample gets a small arrow, along its longer side if the shorter leaves only a stub.
        func reach(_ room: CGFloat) -> CGFloat { fullReach ? 74 : min(74, max(min(38, room * 0.45), side * 0.2)) }
        func outside(_ frame: CGRect) -> CGFloat {
            max(0, usable.minX - frame.minX) + max(0, frame.maxX - usable.maxX)
                + max(0, usable.minY - frame.minY) + max(0, frame.maxY - usable.maxY)
        }
        func candidate(_ normal: CGVector, _ shift: CGFloat, _ reach: CGFloat, _ cost: CGFloat) -> Candidate {
            let tip = CGPoint(x: rect.midX + normal.dx * (rect.width / 2 + 7), y: rect.midY + normal.dy * (rect.height / 2 + 7))
            let center: CGPoint
            if normal.dy == 0 {
                center = CGPoint(x: tip.x + normal.dx * (reach + size.width / 2), y: rect.midY + shift * reach * 0.42)
            } else {
                center = CGPoint(x: tip.x + shift * (reach * 0.62 + size.width / 2),
                                 y: tip.y + normal.dy * (reach * (shift == 0 ? 0.8 : 0.72) + (shift == 0 ? size.height / 2 : 0)))
            }
            let wanted = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
            let frame = label == nil ? wanted : clamp(wanted, into: screen)
            // The side of the caption the arrow leaves from: the one facing the target, or its top or bottom right below it.
            let leaving: CGFloat = normal.dy == 0 ? -normal.dx : -shift
            let gap = label == nil ? 0 : style.tailGap
            let start = leaving == 0 ? CGPoint(x: frame.midX, y: normal.dy > 0 ? frame.minY - gap : frame.maxY + gap)
                                     : CGPoint(x: leaving > 0 ? frame.maxX + gap : frame.minX - gap, y: frame.midY)
            var result = Candidate(line: OverlayShapes.route(from: start, leaving: leaving, to: tip, normal: normal),
                                   normal: normal, label: frame, cost: cost)
            result.cost += 4 * (outside(wanted) + outside(CGRect(origin: tip, size: .zero)) + outside(CGRect(origin: start, size: .zero)))
            if label != nil, frame.intersects(rect.insetBy(dx: -4, dy: -4)) { result.cost += 60 }
            for other in occupied {
                if label != nil, frame.insetBy(dx: -6, dy: -5).intersects(other) { result.cost += 50 }
                if result.line.dropFirst(3).dropLast(3).contains(where: other.insetBy(dx: -3, dy: -3).contains) { result.cost += 14 }
            }
            return result
        }
        var candidates: [Candidate] = []
        for (part, cost) in [(CGFloat(1), CGFloat(0)), (0.72, 8), (1.5, 9)] {
            let high = reach(usable.height) * part, wide = reach(usable.width) * part
            let stub = max(0, 38 - high / part) / 2
            for down in [CGFloat(1), -1] {
                for shift in [CGFloat(-1), 1, 0] { candidates.append(candidate(CGVector(dx: 0, dy: down), shift, high, cost + stub + (shift == 0 ? 6 : 0))) }
            }
            for right in [CGFloat(1), -1] {
                for shift in [CGFloat(0), -1, 1] { candidates.append(candidate(CGVector(dx: right, dy: 0), shift, wide, cost + (shift == 0 ? 1 : 3))) }
            }
        }
        let best = candidates.dropFirst().reduce(candidates[0]) { $1.cost < $0.cost - 0.01 ? $1 : $0 }
        let tip = best.line.last ?? rect.center
        return [.stroke(OverlayShapes.path([best.line]), width: style.strokeWidth, drawOn: true),
                .head(tip, angle: atan2(-best.normal.dy, -best.normal.dx), width: style.strokeWidth)]
            + (label.map { [.pill($0, frame: best.label)] } ?? [])
    }

    /// Centered below the shape, else above or beside it, clear of the other marks.
    private static func captionFrame(size: CGSize, by shape: CGRect, gap: CGFloat, in screen: CGRect,
                                     avoiding occupied: [CGRect]) -> CGRect {
        let screenMargin = margin(in: screen)
        let x = shape.midX - size.width / 2, y = shape.midY - size.height / 2
        let frames = [CGPoint(x: x, y: shape.maxY + gap), CGPoint(x: x, y: shape.minY - gap - size.height),
                      CGPoint(x: shape.maxX + gap, y: y), CGPoint(x: shape.minX - gap - size.width, y: y)]
            .map { clamp(CGRect(origin: $0, size: size), into: screen) }
        let clear = frames.filter { !$0.intersects(shape) }
        for frame in clear {
            guard let collision = occupied.first(where: { $0.intersects(frame) }) else { return frame }
            // Slide along the same edge before putting the caption over the next control.
            guard frame.maxY < shape.minY || frame.minY > shape.maxY else { continue }
            for dx in [collision.maxX + gap - frame.minX, collision.minX - gap - frame.maxX] {
                let shifted = frame.offsetBy(dx: dx, dy: 0)
                if shifted.minX < shape.midX, shifted.maxX > shape.midX,
                   screen.insetBy(dx: screenMargin, dy: screenMargin).contains(shifted),
                   !occupied.contains(where: { $0.intersects(shifted) }) { return shifted }
            }
        }
        // Wide numbered captions can exhaust all four sides of a tightly spaced pair.
        let neighbors = occupied.filter { $0.minX < frames[0].maxX && $0.maxX > frames[0].minX }
        if let top = neighbors.map(\.minY).min(), let bottom = neighbors.map(\.maxY).max() {
            for y in [min(top, shape.minY) - gap - size.height, max(bottom, shape.maxY) + gap] {
                let frame = CGRect(x: frames[0].minX, y: y, width: size.width, height: size.height)
                if screen.insetBy(dx: screenMargin, dy: screenMargin).contains(frame) { return frame }
            }
        }
        return clear.first ?? frames[0]
    }

    /// Next to the rect (right, left, below, above — first that fits), or near the top
    /// center of the main screen when there is no rect.
    private static func noteFrame(text: String, near rect: CGRect?, style: DrawingStyle, in area: CGRect?) -> CGRect {
        let size = noteSize(for: text, style: style, height: (area ?? mainVisibleFrame()).height)
        guard let rect else {
            let screen = area ?? mainVisibleFrame()
            return clamp(CGRect(x: screen.midX - size.width / 2, y: screen.minY + 24,
                                width: size.width, height: size.height), into: screen)
        }
        let screen = area ?? visibleFrame(near: rect.center)
        let gap: CGFloat = 12
        let candidates = [
            CGRect(x: rect.maxX + gap, y: rect.midY - size.height / 2, width: size.width, height: size.height),
            CGRect(x: rect.minX - gap - size.width, y: rect.midY - size.height / 2, width: size.width, height: size.height),
            CGRect(x: rect.midX - size.width / 2, y: rect.maxY + gap, width: size.width, height: size.height),
            CGRect(x: rect.midX - size.width / 2, y: rect.minY - gap - size.height, width: size.width, height: size.height),
        ]
        let usable = screen.insetBy(dx: margin(in: screen), dy: margin(in: screen))
        // Prefer a side where the bubble fits horizontally/vertically after clamping along the other axis.
        let fitting = candidates.enumerated().first { index, frame in
            index < 2 ? (frame.minX >= usable.minX && frame.maxX <= usable.maxX)
                      : (frame.minY >= usable.minY && frame.maxY <= usable.maxY)
        }?.element
        return clamp(fitting ?? candidates[0], into: screen)
    }

    // MARK: - Measuring

    /// The space a caption takes in the look in use.
    static func pillSize(for text: String, presentationMode: Bool = false) -> CGSize {
        pillSize(for: text, step: nil, style: DrawingStyle(AppearanceStore.current, presentationMode: presentationMode))
    }

    private static func pillSize(for text: String, step: Int?, style: DrawingStyle) -> CGSize {
        let textSize = measure(text, font: style.labelFont, maxWidth: .greatestFiniteMagnitude)
        return CGSize(width: numberWidth(step, style: style) + min(textSize.width, labelMaxWidth) + style.captionPadding.width * 2,
                      height: lineHeight(style.labelFont) + style.captionPadding.height * 2)
    }

    /// The number of a step and the space after it.
    private static func numberWidth(_ step: Int?, style: DrawingStyle) -> CGFloat {
        step.map { measure(String($0), font: style.labelFont, maxWidth: .greatestFiniteMagnitude).width + 6 } ?? 0
    }

    private static func noteSize(for text: String, style: DrawingStyle, height: CGFloat) -> CGSize {
        let textSize = measure(text, font: style.noteFont, maxWidth: noteMaxWidth - notePadding.width * 2,
                               paragraph: noteParagraph)
        return CGSize(width: textSize.width + notePadding.width * 2,
                      height: min(textSize.height - noteParagraph.lineSpacing + notePadding.height * 2, max(80, height * 0.6)))
    }

    /// Notes read with a little air between lines.
    private static let noteParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return style
    }()

    private static func measure(_ text: String, font: NSFont, maxWidth: CGFloat, paragraph: NSParagraphStyle? = nil) -> CGSize {
        var attributes: [NSAttributedString.Key: Any] = [.font: font]
        if let paragraph { attributes[.paragraphStyle] = paragraph }
        let rect = NSAttributedString(string: text, attributes: attributes).boundingRect(
            with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading])
        // CATextLayer lays out slightly wider than NSString measuring; leave a little slack.
        return CGSize(width: ceil(rect.width) + 2, height: ceil(rect.height) + 1)
    }

    private static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    // MARK: - Screens

    /// The visible frame (Quartz) of the screen containing `point`, or the nearest screen.
    static func visibleFrame(near point: CGPoint) -> CGRect {
        let screens = NSScreen.screens
        let screen = ScreenGeometry.screen(containingQuartz: point) ?? screens.min { a, b in
            distance(from: point, to: ScreenGeometry.quartzFrame(of: a)) < distance(from: point, to: ScreenGeometry.quartzFrame(of: b))
        }
        guard let screen else { return CGRect(x: 0, y: 0, width: 1440, height: 900) }
        return ScreenGeometry.quartzRect(fromCocoa: screen.visibleFrame)
    }

    private static func mainVisibleFrame() -> CGRect {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return CGRect(x: 0, y: 0, width: 1440, height: 900) }
        return ScreenGeometry.quartzRect(fromCocoa: screen.visibleFrame)
    }

    private static func distance(from p: CGPoint, to r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }

    /// Room kept to the edge; a small sample cannot spare as much as a screen.
    private static func margin(in screen: CGRect) -> CGFloat { min(screenMargin, min(screen.width, screen.height) * 0.05) }

    /// Shifts `frame` so it lies inside `screen` (minus a margin), keeping its size when possible.
    static func clamp(_ frame: CGRect, into screen: CGRect) -> CGRect {
        let bounds = screen.insetBy(dx: margin(in: screen), dy: margin(in: screen))
        guard bounds.width > 0, bounds.height > 0 else { return frame }
        var f = frame
        f.origin.x = min(max(f.minX, bounds.minX), max(bounds.minX, bounds.maxX - f.width))
        f.origin.y = min(max(f.minY, bounds.minY), max(bounds.minY, bounds.maxY - f.height))
        return f
    }

    // MARK: - Layers

    /// Builds a layer tree for `plan` in the host container's (Quartz global) coordinates. Animated, it draws itself in the
    /// look's motion, `delay` seconds from now. `onLight`: what it is over, when that is known.
    static func makeLayer(for plan: OverlayAnnotationPlan, scale: CGFloat, animated: Bool,
                          presentationMode: Bool = false, delay: Double = 0, onLight: Bool? = nil) -> CALayer {
        let look = plan.look
        let style = DrawingStyle(look, presentationMode: presentationMode)
        let ink = OverlayInk(look: look, color: plan.color, onLight: onLight ?? OverlayInk.isOnLight, hasPlate: style.hasPlate)
        let instant = look.motion == .instant || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let appearing = animated ? OverlayMotion(kind: look.motion, start: CACurrentMediaTime()) : nil
        let motion = instant ? nil : appearing
        let group = CALayer()

        func pen(_ width: CGFloat, after wait: Double = 0) -> OverlayPen {
            OverlayPen(ink: ink, style: look.line, width: width, scale: scale, motion: motion, delay: delay + wait)
        }
        // An arrow starts at its caption, so the words come first; a shape is there before its caption.
        var captionDelay = 0.1
        var lineDuration = 0.0

        for element in plan.elements {
            switch element {
            case let .stroke(path, width, drawOn):
                if plan.kind == .arrow { captionDelay = 0 }
                let pen = pen(width, after: plan.kind == .arrow ? 0.035 : 0)
                let sheet = pen.sheet()
                for line in OverlayShapes.lines(of: path) {
                    lineDuration = OverlayMotion.duration(ofLine: CGFloat(line.count) * OverlayShapes.step)
                    pen.line(line, duration: drawOn ? lineDuration : nil).forEach(sheet.addSublayer)
                    if look.motion == .trail, drawOn, let comet = pen.comet(line, duration: lineDuration) { sheet.addSublayer(comet) }
                }
                group.addSublayer(sheet)

            case let .head(tip, angle, width):
                // Under the same shadow as its line, so the two read as one stroke.
                (group.sublayers?.last ?? group).addSublayer(
                    pen(width, after: 0.035).head(at: tip, angle: angle, after: lineDuration * 0.72))

            case let .corners(path, width):
                let pen = pen(width), sheet = pen.sheet(), box = path.boundingBoxOfPath
                for line in OverlayShapes.lines(of: path) {
                    let corner = CALayer(), middle = line[line.count / 2]
                    let right: CGFloat = middle.x > box.midX ? 1 : -1, down: CGFloat = middle.y > box.midY ? 1 : -1
                    let color = look.line == .gradient ? ink.tail.blended(withFraction: (right + down + 2) / 4, of: ink.line) : nil
                    pen.line(OverlayShapes.resampled(line, every: 1), color: color, blend: false, duration: nil).forEach(corner.addSublayer)
                    motion?.settle(corner, from: CGVector(dx: right * 7, dy: down * 7), after: delay)
                    sheet.addSublayer(corner)
                }
                group.addSublayer(sheet)

            case let .fill(path):
                let marker = markerLayer(path, ink: ink, line: look.line, scale: scale)
                motion?.animate(marker, "transform.scale.x", after: delay, for: 0.24) { max(0.001, OverlayMotion.pen($0)) }
                group.addSublayer(marker)

            case let .pill(text, frame):
                let caption = captionLayer(text, step: plan.step, frame: frame, ink: ink, scale: scale, style: style)
                group.addSublayer(caption)
                if let motion {
                    group.addSublayer(reveal(caption, text: text, motion: motion, delay: delay + captionDelay, ink: ink))
                }

            case let .bubble(text, frame):
                let bubble = bubbleLayer(text: text, frame: frame, ink: ink, scale: scale, style: style)
                motion?.settle(bubble, from: CGVector(dx: 0, dy: 8), after: delay)
                group.addSublayer(bubble)
            }
        }
        if instant { appearing?.fadeIn(group, after: delay) }
        return group
    }

    /// A marker stroke, light enough to read the text under it. It grows from its left edge.
    private static func markerLayer(_ path: CGPath, ink: OverlayInk, line: AppearanceStyle.Line, scale: CGFloat) -> CALayer {
        let area = path.boundingBoxOfPath
        let marker: CALayer
        if line == .gradient {
            let gradient = CAGradientLayer()
            gradient.colors = [ink.tail.withAlphaComponent(ink.marker.alphaComponent).cgColor, ink.marker.cgColor]
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.cornerRadius = 4
            marker = gradient
        } else {
            let shape = CAShapeLayer()
            var move = CGAffineTransform(translationX: -area.minX, y: -area.minY)
            shape.path = path.copy(using: &move)
            let size = area.size
            if line == .sketch {
                let edge = [CGPoint(x: -1, y: 2), CGPoint(x: size.width + 2, y: -1), CGPoint(x: size.width - 2, y: size.height - 1),
                            CGPoint(x: 2, y: size.height + 1), CGPoint(x: -1, y: 2)]
                shape.path = OverlayShapes.path([OverlayShapes.wobbled(OverlayShapes.resampled(edge), by: 1.8)])
            } else if line == .pen {
                // The slanted ends of a broad nib.
                let lean = min(7, size.height * 0.35, size.width / 4), nib = CGMutablePath()
                nib.addLines(between: [CGPoint(x: lean, y: 0), CGPoint(x: size.width + lean / 2, y: 0),
                                       CGPoint(x: size.width - lean, y: size.height), CGPoint(x: -lean / 2, y: size.height)])
                nib.closeSubpath()
                shape.path = nib
            }
            shape.fillColor = ink.marker.cgColor
            if line == .glow {
                shape.shadowColor = ink.glow.cgColor
                // Scale by the fill's alpha: shadowPath bypasses Core Animation's alpha-weighted mask shadow.
                shape.shadowOpacity = Float(ink.marker.alphaComponent)
                shape.shadowRadius = 7
                shape.shadowOffset = .zero
                shape.shadowPath = shape.path
            }
            marker = shape
        }
        marker.contentsScale = scale
        marker.anchorPoint = CGPoint(x: 0, y: 0.5)
        marker.bounds = area.size.rect
        marker.position = CGPoint(x: area.minX, y: area.midY)
        return marker
    }

    /// A caption: the number of its step in the line's color, then the words. Without a plate a soft halo carries
    /// them, close to the letters and once more wide, so they read on the opposite background as well.
    private static func captionLayer(_ text: String, step: Int?, frame: CGRect, ink: OverlayInk, scale: CGFloat,
                                     style: DrawingStyle) -> CALayer {
        let caption = CALayer()
        caption.frame = frame
        caption.contentsScale = scale
        if style.hasPlate {
            caption.backgroundColor = ink.plate.withAlphaComponent(0.91).cgColor
            caption.cornerRadius = min(13, frame.height / 2)
            caption.cornerCurve = .continuous
            caption.shadowColor = NSColor.black.cgColor
            caption.shadowOpacity = style.plateShadowOpacity
            caption.shadowRadius = 5
            caption.shadowOffset = CGSize(width: 0, height: 2)
            caption.shadowPath = CGPath(roundedRect: frame.size.rect, cornerWidth: caption.cornerRadius,
                                        cornerHeight: caption.cornerRadius, transform: nil)
        }
        let height = lineHeight(style.labelFont), top = (frame.height - height) / 2
        let numberWidth = numberWidth(step, style: style)
        // Each shadow needs a layer of its own, the widest at the bottom.
        func add(_ text: String, _ color: NSColor, x: CGFloat, width: CGFloat, over tint: NSColor, shadows: [(CGFloat, Float)]) {
            for shadow in style.hasPlate ? [nil] : shadows.map(Optional.some) {
                let words = textLayer(text, font: style.labelFont, color: color, wrapped: false, scale: scale)
                words.frame = CGRect(x: x, y: top, width: width, height: height)
                if let shadow {
                    words.shadowColor = tint.cgColor
                    words.shadowRadius = shadow.0
                    words.shadowOpacity = shadow.1
                    words.shadowOffset = .zero
                }
                caption.addSublayer(words)
            }
        }
        if let step {
            add(String(step), ink.line, x: style.captionPadding.width, width: numberWidth, over: ink.shadow, shadows: [(2.2, ink.shadowOpacity), (0.9, 0.5)])
        }
        let x = style.captionPadding.width + numberWidth
        add(text, ink.caption, x: x, width: frame.width - x - style.captionPadding.width, over: ink.captionHalo,
            shadows: [(4.5, 0.75), (2.4, 1), (1, 1)])
        return caption
    }

    /// Uncovers the caption from left to right. Returns the spark that writes it and goes out at its end.
    private static func reveal(_ caption: CALayer, text: String, motion: OverlayMotion, delay: Double,
                               ink: OverlayInk) -> CALayer {
        let duration = OverlayMotion.duration(ofCaption: text), size = caption.bounds.size
        // The mask's soft right edge moves from before the first letter's shadow to just past the last letter, the spark at it.
        let last = size.width + 12, way = last + 14, soft: CGFloat = 10, room: CGFloat = 20
        let mask = CAGradientLayer()
        mask.frame = CGRect(x: -room, y: -room, width: last + room, height: size.height + 2 * room)
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        mask.locations = [0, NSNumber(value: Double(1 - soft / (last + room))), 1]
        let place = mask.position.x
        motion.animate(mask, "position.x", after: delay, for: duration) { place - way * CGFloat(1 - $0) }
        caption.mask = mask
        // Drop the mask once the reveal ends so the mark stops keeping an offscreen pass alive.
        let removeDelay = max(0, (motion.start + delay + duration) - CACurrentMediaTime()) + 0.05
        Task { @MainActor [weak caption, weak mask] in
            do { try await Task.sleep(for: .seconds(removeDelay)) } catch { return }
            guard let caption, let mask, caption.mask === mask else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            caption.mask = nil
            CATransaction.commit()
        }

        let spark = CALayer(), end = caption.frame.minX + last - 3
        spark.bounds = CGRect(x: 0, y: 0, width: 4.5, height: 4.5)
        spark.position = CGPoint(x: end, y: caption.frame.midY)
        spark.cornerRadius = 2.25
        spark.backgroundColor = ink.spark.cgColor
        spark.shadowColor = ink.glow.cgColor
        spark.shadowOpacity = 1
        spark.shadowRadius = 4
        spark.shadowOffset = .zero
        spark.shadowPath = CGPath(ellipseIn: spark.bounds, transform: nil)
        spark.opacity = 0
        let whole = duration + 0.1
        motion.animate(spark, "position.x", after: delay, for: duration) { end - way * CGFloat(1 - $0) }
        motion.animate(spark, "opacity", after: delay, for: whole) { min(1, $0 * whole / 0.03, max(0, (whole - $0 * whole) / 0.09)) }
        motion.animate(spark, "transform.scale", after: delay, for: whole) { min(1, max(0.01, (whole - $0 * whole) / 0.09)) }
        return spark
    }

    /// A note: a quiet rounded card in the system's light or dark look, tinted with the palette, with a soft shadow. The
    /// shadow is on an outer unclipped layer; the fill and text on an inner clipped one.
    private static func bubbleLayer(text: String, frame: CGRect, ink: OverlayInk, scale: CGFloat, style: DrawingStyle) -> CALayer {
        let radius: CGFloat = 13
        let dark = NSApplication.shared.effectiveAppearance.uiIsDark
        let fill = dark ? ink.plate.withAlphaComponent(0.96) : NSColor(white: 1, alpha: 0.97)
        let outer = CALayer()
        outer.frame = frame
        outer.shadowColor = ink.plate.cgColor
        outer.shadowOpacity = style.noteShadowOpacity
        outer.shadowRadius = 14
        // The overlay's container is flipped (y down): a positive offset drops the shadow below.
        outer.shadowOffset = CGSize(width: 0, height: 5)
        outer.shadowPath = CGPath(roundedRect: frame.size.rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        let bubble = CALayer()
        bubble.frame = frame.size.rect
        bubble.backgroundColor = fill.cgColor
        bubble.cornerRadius = radius
        bubble.cornerCurve = .continuous
        bubble.masksToBounds = true
        let label = textLayer(text, font: style.noteFont, color: dark ? .white : NSColor(white: 0, alpha: 0.85), wrapped: true, scale: scale,
                              paragraph: noteParagraph)
        label.frame = frame.size.rect.insetBy(dx: notePadding.width, dy: notePadding.height)
        // The spacing after the last line only fits below the text.
        label.frame.size.height += noteParagraph.lineSpacing
        bubble.addSublayer(label)
        outer.addSublayer(bubble)
        return outer
    }

    /// Where the agent's name stands when nothing is in its way, from the pointer's tip.
    nonisolated static let cursorNamePlace = CGPoint(x: 15, y: 18)

    /// Where the name stands, from the tip of a pointer at `tip`: 8 pt clear of every text and of the edge of `screen`, and
    /// off the marks' lines. A `current` place that is still clear stays.
    static func cursorNamePlace(at tip: CGPoint, size: CGSize, among plans: [OverlayAnnotationPlan], in screen: CGRect,
                                current: CGPoint? = nil) -> CGPoint {
        let gap: CGFloat = 8, usable = screen.insetBy(dx: gap, dy: gap)
        var texts: [CGRect] = [], fills: [CGRect] = [], lines: [CGPoint] = []
        for element in plans.lazy.filter({ $0.bounds.insetBy(dx: -200, dy: -100).contains(tip) }).flatMap(\.elements) {
            switch element {
            case let .pill(_, frame), let .bubble(_, frame): texts.append(frame.insetBy(dx: -gap, dy: -gap))
            case let .fill(path): fills.append(path.boundingBoxOfPath)
            case let .stroke(path, _, _), let .corners(path, _): lines += OverlayShapes.lines(of: path).joined()
            case let .head(point, _, _): lines.append(point)
            }
        }
        /// The name kept on the screen, and what it would cover.
        func placed(_ place: CGPoint) -> (place: CGPoint, cost: Int) {
            var frame = CGRect(x: tip.x + place.x, y: tip.y + place.y, width: size.width, height: size.height)
            frame.origin.x = max(min(frame.minX, usable.maxX - size.width), usable.minX)
            frame.origin.y = max(min(frame.minY, usable.maxY - size.height), usable.minY)
            var cost = 0
            if frame.intersects(CGRect(x: tip.x - 2, y: tip.y - 2, width: 17, height: 19)) { cost += 1000 }
            if texts.contains(where: frame.intersects) { cost += 1000 }
            if fills.contains(where: frame.intersects) { cost += 100 }
            if lines.contains(where: frame.insetBy(dx: -4, dy: -4).contains) { cost += 100 }
            return (CGPoint(x: frame.minX - tip.x, y: frame.minY - tip.y), cost)
        }
        if let current, case let kept = placed(current), kept.cost == 0, hypot(kept.place.x - current.x, kept.place.y - current.y) < 0.5 { return current }
        let above = -size.height - 12, beside = 8 - size.height / 2
        let places = [cursorNamePlace, CGPoint(x: 8, y: above), CGPoint(x: 8, y: above - 14), CGPoint(x: 24, y: beside),
                      CGPoint(x: -size.width - 10, y: beside), CGPoint(x: -size.width - 4, y: 22), CGPoint(x: 24, y: -size.height),
                      CGPoint(x: -size.width - 10, y: -size.height), CGPoint(x: 8, y: above - 28)].map(placed)
        return places.dropFirst().reduce(places[0]) { $1.cost < $0.cost ? $1 : $0 }.place
    }

    /// An accent pointer whose tip is the layer's origin, with the agent's name at `place`. Returns the name's layer.
    @discardableResult
    static func buildCursorBadge(in badge: CALayer, scale: CGFloat, nameAt place: CGPoint = cursorNamePlace) -> CALayer {
        let pointer = CAShapeLayer()
        let path = CGMutablePath()
        path.addLines(between: [.zero, CGPoint(x: 15, y: 8.4), CGPoint(x: 8.4, y: 10.2), CGPoint(x: 5, y: 16.6)])
        path.closeSubpath()
        pointer.path = path
        pointer.fillColor = Brand.accent.cgColor
        pointer.strokeColor = NSColor.white.cgColor
        pointer.lineWidth = 1.8
        pointer.lineJoin = .round
        pointer.contentsScale = scale
        let strokeOutline = path.copy(strokingWithWidth: pointer.lineWidth, lineCap: .butt, lineJoin: .round,
                                      miterLimit: pointer.miterLimit)
        let pointerShadow = CGMutablePath()
        pointerShadow.addPath(path)
        pointerShadow.addPath(strokeOutline)
        pointer.shadowPath = pointerShadow
        let pill = CALayer()
        for layer in [pointer, pill] {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.35
            layer.shadowRadius = 2.5
            layer.shadowOffset = CGSize(width: 0, height: 1.5)
        }
        badge.addSublayer(pointer)

        let text = Brand.name // the agent, whichever model drives it
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let line = ceil(font.ascender - font.descender + font.leading)
        let size = CGSize(width: ceil((text as NSString).size(withAttributes: [.font: font]).width) + 18, height: line + 7)
        pill.frame = CGRect(origin: place, size: size)
        pill.backgroundColor = Brand.accent.cgColor
        pill.cornerRadius = size.height / 2
        pill.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: size),
                                 cornerWidth: size.height / 2, cornerHeight: size.height / 2, transform: nil)
        let colors = AppearanceStore.current.colors
        let label = textLayer(text, font: font, color: NSColor(colors.ink(on: colors.accent)),
                                             wrapped: false, scale: scale)
        label.alignmentMode = .center
        label.frame = CGRect(x: 0, y: (size.height - line) / 2, width: size.width, height: line)
        pill.addSublayer(label)
        badge.addSublayer(pill)
        return pill
    }

    static func textLayer(_ text: String, font: NSFont, color: NSColor, wrapped: Bool, scale: CGFloat,
                          paragraph: NSParagraphStyle? = nil) -> CATextLayer {
        let layer = CATextLayer()
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if let paragraph { attributes[.paragraphStyle] = paragraph }
        layer.string = NSAttributedString(string: text, attributes: attributes)
        layer.isWrapped = wrapped
        layer.truncationMode = .end
        layer.contentsScale = scale
        layer.alignmentMode = .left
        return layer
    }

    /// Debug (`--panel-snapshot`): renders annotations offscreen, the way the overlay builds them, to a PNG.
    static func debugRender(_ annotations: [ResolvedAnnotation], over background: NSColor, to url: URL,
                            presentationMode: Bool = false) -> String {
        let plans = annotations.compactMap { plan(for: $0, presentationMode: presentationMode) }
        guard !plans.isEmpty else { return "nothing to draw" }
        let canvas = plans.reduce(CGRect.null) { $0.union($1.bounds) }.insetBy(dx: -32, dy: -32).integral
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width * scale),
                                         pixelsHigh: Int(canvas.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                         bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return "no bitmap" }
        // Same structure as an overlay window: unflipped root, flipped child, container in Quartz coordinates.
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: canvas.size)
        root.backgroundColor = background.cgColor
        let flipped = CALayer()
        flipped.isGeometryFlipped = true
        flipped.frame = root.bounds
        root.addSublayer(flipped)
        let container = CALayer()
        container.bounds = canvas
        container.position = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
        flipped.addSublayer(container)
        for plan in plans {
            container.addSublayer(makeLayer(for: plan, scale: scale, animated: false, presentationMode: presentationMode))
        }
        let cg = context.cgContext
        cg.scaleBy(x: scale, y: scale)
        root.render(in: cg)
        guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else {
            return "could not write \(url.path)"
        }
        return "canvas \(canvas)"
    }

    /// Fades a mark out from however it looks now, its lines wiped from their beginning.
    static func fadeOut(_ layer: CALayer, duration: CFTimeInterval) {
        func wipe(_ layer: CALayer) {
            if layer.name == OverlayPen.lineName {
                let wipe = CABasicAnimation(keyPath: "strokeStart")
                wipe.fromValue = 0
                wipe.toValue = 1
                wipe.duration = duration
                wipe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(wipe, forKey: "wipe")
            }
            layer.mask.map(wipe)
            layer.sublayers?.forEach(wipe)
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
        fade.toValue = 0
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.opacity = 0
        layer.add(fade, forKey: "fadeOut")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { wipe(layer) }
    }

    static func fadeIn(_ layer: CALayer, duration: CFTimeInterval, delay: CFTimeInterval, now: CFTimeInterval) {
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 0
        anim.toValue = 1
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        if delay > 0 {
            anim.beginTime = now + delay
            anim.fillMode = .backwards
        }
        layer.add(anim, forKey: "fadeIn")
    }
}

private extension CGSize {
    var rect: CGRect { CGRect(origin: .zero, size: self) }
}
