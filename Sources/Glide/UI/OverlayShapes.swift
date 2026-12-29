import CoreGraphics
import Foundation

/// The geometry of the on-screen marks: evenly spaced points, so every line style can work along them.
enum OverlayShapes {
    static let step: CGFloat = 2.5

    /// Points along the curve at equal distances, the last one exactly at its end.
    static func resampled(_ points: [CGPoint], every step: CGFloat = step) -> [CGPoint] {
        guard var last = points.first else { return [] }
        var result = [last], carried: CGFloat = 0
        for point in points.dropFirst() {
            let length = hypot(point.x - last.x, point.y - last.y)
            guard length > 0 else { continue }
            var at = step - carried
            while at <= length {
                result.append(last.toward(point, at / length))
                at += step
            }
            carried = length - (at - step)
            last = point
        }
        if let end = result.last, hypot(last.x - end.x, last.y - end.y) > 0.3 { result.append(last) }
        return result
    }

    static func bezier(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> [CGPoint] {
        (0...48).map { index in
            let t = CGFloat(index) / 48, u = 1 - t
            let p = u * u * u, q = 3 * u * u * t, r = 3 * u * t * t, s = t * t * t
            return CGPoint(x: p * a.x + q * b.x + r * c.x + s * d.x, y: p * a.y + q * b.y + r * c.y + s * d.y)
        }
    }

    /// From the caption to the target: it leaves along `leaving` and arrives against `normal`, the target edge's outward normal.
    static func route(from start: CGPoint, leaving: CGFloat, to tip: CGPoint, normal: CGVector) -> [CGPoint] {
        let reach = max(min(18, hypot(tip.x - start.x, tip.y - start.y) * 0.6), hypot(tip.x - start.x, tip.y - start.y) * 0.45)
        let out = leaving == 0 ? CGPoint(x: start.x, y: start.y + (tip.y - start.y) * 0.4)
                               : CGPoint(x: start.x + leaving * reach, y: start.y)
        return resampled(bezier(start, out, CGPoint(x: tip.x + normal.dx * reach * 0.85, y: tip.y + normal.dy * reach * 0.85), tip))
    }

    /// A loop drawn by hand around `rect`: a soft superellipse whose end slips just inside its beginning.
    static func loop(around rect: CGRect) -> [CGPoint] {
        let a = rect.width / 2 + 9, b = rect.height / 2 + 7
        let power: CGFloat = rect.width > rect.height * 2.4 ? 0.62 : 0.86
        func soft(_ value: CGFloat) -> CGFloat { (value < 0 ? -1 : 1) * pow(abs(value), power) }
        return resampled((0...90).map { index in
            let t = CGFloat(index) / 90, angle = (-128 + t * 384) * .pi / 180, swell = 1.03 - 0.05 * t
            return CGPoint(x: rect.midX + a * swell * soft(cos(angle)), y: rect.midY + b * swell * soft(sin(angle)))
        })
    }

    /// The four corners of `box`, each from one arm to the other.
    static func corners(of box: CGRect) -> [[CGPoint]] {
        let arm = min(max(min(box.width, box.height) * 0.3, 6), 11) * 0.55, radius: CGFloat = min(5, min(box.width, box.height) / 3)
        return [(box.minX, box.minY, 1, 1), (box.maxX, box.minY, -1, 1), (box.maxX, box.maxY, -1, -1), (box.minX, box.maxY, 1, -1)]
            .map { (x: CGFloat, y: CGFloat, right: CGFloat, down: CGFloat) in
                let a = CGPoint(x: x + right * radius, y: y), b = CGPoint(x: x, y: y + down * radius)
                let bend = (0...10).map { index -> CGPoint in
                    let t = CGFloat(index) / 10, u = 1 - t
                    return CGPoint(x: u * u * a.x + 2 * u * t * x + t * t * b.x, y: u * u * a.y + 2 * u * t * y + t * t * b.y)
                }
                return [CGPoint(x: a.x + right * arm, y: y)] + bend + [CGPoint(x: x, y: b.y + down * arm)]
            }
    }

    /// Freehand points as one flowing line. Gentle turns melt into a curve; a sharp corner is only rounded, so a drawn
    /// check mark or frame keeps its shape.
    static func smoothed(_ points: [CGPoint]) -> [CGPoint] {
        var clean: [CGPoint] = []
        for point in points where clean.last.map({ hypot($0.x - point.x, $0.y - point.y) > 0.5 }) ?? true { clean.append(point) }
        guard clean.count > 2 else { return resampled(clean) }
        var result = [clean[0]]
        for index in 1..<(clean.count - 1) {
            let a = clean[index - 1], b = clean[index], c = clean[index + 1]
            let before = hypot(b.x - a.x, b.y - a.y), after = hypot(c.x - b.x, c.y - b.y)
            var turn = abs(atan2(c.y - b.y, c.x - b.x) - atan2(b.y - a.y, b.x - a.x))
            if turn > .pi { turn = 2 * .pi - turn }
            let sharp = min(max((turn - 0.9) / 0.5, 0), 1)
            func cut(_ length: CGFloat) -> CGFloat { length / 2 * (1 - sharp) + min(length / 2, 14) * sharp }
            let from = b.toward(a, cut(before) / before), to = b.toward(c, cut(after) / after)
            result += (0...12).map { step in
                let t = CGFloat(step) / 12, u = 1 - t
                return CGPoint(x: u * u * from.x + 2 * u * t * b.x + t * t * to.x, y: u * u * from.y + 2 * u * t * b.y + t * t * to.y)
            }
        }
        return resampled(result + [clean[clean.count - 1]])
    }

    /// How much a hand trembles along a line of `count` points: a short one leaves it no time.
    static func tremble(_ count: Int) -> CGFloat { min(2.2, 1.2 + CGFloat(count) * 0.035) }

    /// A tremble of the hand: always the same for the same line and `pass`, and none at its end, where an arrowhead sits.
    static func wobbled(_ points: [CGPoint], by amount: CGFloat? = nil, pass: Int = 0) -> [CGPoint] {
        let amount = amount ?? tremble(points.count), seed = CGFloat(pass) * 17
        func random(_ seed: CGFloat) -> CGFloat {
            let x = sin(seed * 127.1) * 43758.5453
            return x - floor(x)
        }
        func noise(_ x: CGFloat) -> CGFloat {
            let cell = floor(x), f = x - cell
            let a = random(cell + 57), b = random(cell + 58)
            return (a + (b - a) * f * f * (3 - 2 * f)) * 2 - 1
        }
        return points.enumerated().map { index, point in
            let s = CGFloat(index) * 0.12 + seed, calm = min(1, CGFloat(points.count - 1 - index) / 6) * amount
            return CGPoint(x: point.x + noise(s) * calm, y: point.y + noise(s + 40) * calm)
        }
    }

    /// A pen stroke as a filled outline: thin where it starts, full in the middle, thinner again at the end.
    static func penOutline(_ points: [CGPoint], width: CGFloat) -> CGPath {
        guard points.count > 1 else { return CGMutablePath() }
        var left: [CGPoint] = [], right: [CGPoint] = []
        for (index, point) in points.enumerated() {
            let a = points[max(0, index - 2)], b = points[min(points.count - 1, index + 2)]
            let length = max(hypot(b.x - a.x, b.y - a.y), 0.001)
            let t = CGFloat(index) / CGFloat(points.count - 1)
            let half = width * (0.3 + 1.45 * pow(max(0, sin(.pi * min(1, 0.04 + t * 0.9))), 1.3)) / 2
            let nx = -(b.y - a.y) / length * half, ny = (b.x - a.x) / length * half
            left.append(CGPoint(x: point.x + nx, y: point.y + ny))
            right.append(CGPoint(x: point.x - nx, y: point.y - ny))
        }
        let body = CGMutablePath()
        body.addLines(between: left + right.reversed())
        body.closeSubpath()
        // Joined, because outlines that run opposite ways would cut holes into each other.
        var path: CGPath = body
        for (point, width) in [(points[0], hypot(left[0].x - right[0].x, left[0].y - right[0].y)),
                               (points[points.count - 1], hypot(left[left.count - 1].x - right[right.count - 1].x,
                                                                left[left.count - 1].y - right[right.count - 1].y))] {
            path = path.union(CGPath(ellipseIn: CGRect(x: point.x - width / 2, y: point.y - width / 2, width: width, height: width), transform: nil))
        }
        return path
    }

    static func path(_ lines: [[CGPoint]]) -> CGPath {
        let path = CGMutablePath()
        for line in lines where line.count > 1 {
            path.move(to: line[0])
            // Through the middle of every piece, so not even a tiny mark shows its points.
            for index in line.indices.dropFirst().dropLast() { path.addQuadCurve(to: line[index].toward(line[index + 1], 0.5), control: line[index]) }
            path.addLine(to: line[line.count - 1])
        }
        return path
    }

    /// The points of every line in `path`.
    static func lines(of path: CGPath) -> [[CGPoint]] {
        var lines: [[CGPoint]] = []
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: lines.append([points[0]])
            case .addLineToPoint: lines[lines.count - 1].append(points[0])
            case .addQuadCurveToPoint: lines[lines.count - 1].append(points[1])
            case .addCurveToPoint: lines[lines.count - 1].append(points[2])
            case .closeSubpath: if let first = lines.last?.first { lines[lines.count - 1].append(first) }
            @unknown default: break
            }
        }
        return lines
    }
}

extension CGPoint {
    func toward(_ other: CGPoint, _ amount: CGFloat) -> CGPoint {
        CGPoint(x: x + (other.x - x) * amount, y: y + (other.y - y) * amount)
    }
}
