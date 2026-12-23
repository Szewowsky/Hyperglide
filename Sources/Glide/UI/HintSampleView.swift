import SwiftUI
import GlideCore

/// A live sample of an on-screen mark in `style`, drawn by the same code as the real one.
struct HintSampleView: View {
    enum Kind: String, CaseIterable { case arrow, box, circle, highlight, path, steps }

    var style: AppearanceStyle
    var kind: Kind = .arrow
    /// The caption; nil draws only the mark. For `.steps` every line of it is one step.
    var caption: String?
    /// Where the thing pointed at is, in this view. `.steps` points at `rows(around:in:)`.
    var target: CGRect
    /// The mark is drawn anew each time this changes; without a change it stands still.
    var replay: Int = 0
    /// What `.steps` points at instead, in order.
    var stepTargets: [CGRect] = []
    /// What a caption keeps clear of.
    var avoiding: [CGRect] = []
    /// The background it is shown on.
    var onLight = false
    /// Whether a new color or line melts in. Off while a color is being dragged: the mark just follows it.
    var flows = true
    /// The way an `.arrow` without a caption takes, instead of the one laid out for the target.
    var route: [CGPoint]?

    /// What of the style a mark that stands still shows.
    fileprivate struct Paint: Equatable {
        let colors: PaletteColors, line: AppearanceStyle.Line, weight: AppearanceStyle.Weight, plate: Bool
    }
    fileprivate var paint: Paint { Paint(colors: style.colors, line: style.line, weight: style.weight, plate: style.captionPlate) }

    var body: some View {
        HintSample(sample: self).allowsHitTesting(false).accessibilityHidden(true)
    }

    /// The marks laid out inside `area`.
    @MainActor
    func plans(in area: CGRect) -> [OverlayAnnotationPlan] {
        func plan(_ kind: Annotation.Kind, _ rect: CGRect, _ label: String?, step: Int? = nil,
                  avoiding occupied: [CGRect] = []) -> OverlayAnnotationPlan? {
            let points = kind == .path ? Self.scribble(in: rect) : []
            return OverlayDrawing.plan(for: ResolvedAnnotation(kind: kind, rect: rect, points: points, label: label, color: nil),
                                       avoiding: avoiding + occupied, step: step, look: style, in: area)
        }
        if kind == .arrow, let route, let tip = route.last, route.count > 1 {
            let points = style.line == .sketch ? Self.trembling(route) : route
            let before = route[max(0, route.count - 3)], width = CGFloat(style.weight.width)
            let line = OverlayShapes.path([points])
            return [OverlayAnnotationPlan(kind: .arrow, elements: [.stroke(line, width: width, drawOn: true),
                                                                   .head(tip, angle: atan2(tip.y - before.y, tip.x - before.x), width: width)],
                                          look: style, bounds: line.boundingBoxOfPath)]
        }
        switch kind {
        case .arrow: return [plan(.arrow, target, caption)].compactMap { $0 }
        case .box: return [plan(.box, target, caption)].compactMap { $0 }
        case .circle: return [plan(.circle, target, caption)].compactMap { $0 }
        case .highlight: return [plan(.highlight, target, caption)].compactMap { $0 }
        case .path: return [plan(.path, target, caption)].compactMap { $0 }
        case .steps:
            let targets = stepTargets.isEmpty ? Self.rows(around: target, in: area.size) : stepTargets
            let labels = caption?.split(separator: "\n").map(String.init) ?? []
            var plans: [OverlayAnnotationPlan] = []
            for (index, rect) in targets.enumerated() {
                let label = labels.isEmpty ? nil : labels[min(index, labels.count - 1)]
                let others = targets.filter { $0 != rect } + plans.map(\.bounds)
                if let plan = plan(.arrow, rect, label, step: label == nil ? nil : index + 1, avoiding: others) { plans.append(plan) }
            }
            return plans
        }
    }

    /// A hand's tremble large enough to see on a line this short. It calms down toward both ends.
    private static func trembling(_ points: [CGPoint]) -> [CGPoint] {
        points.enumerated().map { index, point in
            let along = CGFloat(index) * OverlayShapes.step, left = CGFloat(points.count - 1 - index)
            let sway = 1.6 * (0.75 * sin(along * 0.25) + 0.25 * sin(along * 0.44 + 1)) * min(1, left / 5) * min(1, CGFloat(index) / 3)
            return CGPoint(x: point.x, y: point.y + sway)
        }
    }

    /// The three rows `.steps` points at unless given its own: one above another around `target`, inside `size`.
    static func rows(around target: CGRect, in size: CGSize) -> [CGRect] {
        let pitch = max(target.height / 3, min(size.height / 3, 30)), height = min(pitch * 0.62, target.height)
        let middle = min(max(target.midY, pitch * 1.5), max(pitch * 1.5, size.height - pitch * 1.5))
        return (0..<3).map {
            CGRect(x: target.minX, y: middle + CGFloat($0 - 1) * pitch - height / 2, width: target.width, height: height)
        }
    }

    /// A wave under the target, like one drawn by hand.
    private static func scribble(in rect: CGRect) -> [CGPoint] {
        (0...24).map { index in
            let t = CGFloat(index) / 24
            return CGPoint(x: rect.minX + rect.width * t, y: rect.midY - sin(t * 3 * .pi) * rect.height * 0.35 * (1 - t * 0.35))
        }
    }
}

private struct HintSample: NSViewRepresentable {
    let sample: HintSampleView

    func makeNSView(context: Context) -> HintSampleCanvas { HintSampleCanvas(sample) }
    func updateNSView(_ view: HintSampleCanvas, context: Context) { view.show(sample) }
}

/// Hosts the layers of the sample marks. Without a window's compositor (`cacheDisplay`) it draws them itself.
final class HintSampleCanvas: NSView {
    private var sample: HintSampleView
    private var drawnSize = CGSize.zero
    private var drawnScale: CGFloat = 0
    private let marks = CALayer()

    init(_ sample: HintSampleView) {
        self.sample = sample
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        marks.masksToBounds = true
        layer?.addSublayer(marks)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ new: HintSampleView) {
        let old = sample
        sample = new
        let changed = old.paint != new.paint || old.kind != new.kind || old.caption != new.caption
            || old.target != new.target || old.stepTargets != new.stepTargets || old.avoiding != new.avoiding || old.onLight != new.onLight
            || old.route != new.route
        if old.replay != new.replay {
            marks.removeAnimation(forKey: "flow")
            redraw(animated: true)
        } else if changed {
            if new.flows, old.paint != new.paint { flow() } else { marks.removeAnimation(forKey: "flow") }
            redraw(animated: false)
        }
    }

    override func layout() {
        super.layout()
        if drawnSize != bounds.size { redraw(animated: false) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if drawnSize != .zero, let scale = window?.backingScaleFactor, scale != drawnScale { redraw(animated: false) }
    }

    private func flow() {
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.25
        marks.add(fade, forKey: "flow")
    }

    private func redraw(animated: Bool) {
        drawnSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        marks.frame = bounds
        marks.sublayers?.forEach { $0.removeFromSuperlayer() }
        guard bounds.width > 0, bounds.height > 0 else { return }
        AppearanceWork.note(.layers)
        drawnScale = window?.backingScaleFactor ?? 2
        for (index, plan) in sample.plans(in: bounds).enumerated() {
            marks.addSublayer(OverlayDrawing.makeLayer(for: plan, scale: drawnScale, animated: animated,
                                                       delay: Double(index) * 0.28, onLight: sample.onLight))
        }
    }
}
