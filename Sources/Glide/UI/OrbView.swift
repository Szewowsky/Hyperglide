import SwiftUI
import GlideCore

/// The Hyperglide orb: the logo's ribbons in one of the orb characters, showing `state`.
///
/// The view is exactly `size` x `size`. The shadow, the corners of the frame orb, the drop's orbit and the signs reach up to
/// `margin(size:)` beyond it and are not clipped, so a window around the orb must leave that much room on every side.
/// The drawing is hidden from accessibility: the caller names the orb and its state.
struct OrbView: View {
    var style: AppearanceStyle
    var state: OrbState = .idle
    /// The ball's diameter in points.
    var size: CGFloat = 44
    /// A label beside the orb names the state, so the orb leaves out the sign that would repeat it.
    var hasLabel = false
    /// Shows the state's pose and draws no frames, also in a state that would keep moving. An orb in motion goes on until it
    /// passes that pose.
    var isStill = false
    /// Whether the state's sign is drawn.
    var showsSign = true
    /// Whether a new palette flows in. Off while a color is being dragged: the orb would trail behind it.
    var flowsColor = true

    /// The orbs good enough to choose in Settings.
    static let offered: [AppearanceStyle.Orb] = [.wave, .drop, .buddy, .clasp, .frame]

    static func margin(size: CGFloat) -> CGFloat { OrbDrawing.margin(size: size) }

    /// Every frame any orb has drawn, for tests.
    nonisolated(unsafe) static var drawnFrames = 0

    @State private var clock = OrbClock()
    @State private var pace = OrbClock.Pace.rest
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // The voice level changes many times a second. It goes past SwiftUI, into the clock, and the next frame takes it.
        let _ = clock.follow(orb: style.orb, state: state, colors: style.colors, still: reduceMotion || isStill, keepsLevel: !reduceMotion,
                             flowsColor: flowsColor, hasLabel: hasLabel)
        Color.clear
            .frame(width: size, height: size)
            .overlay {
                OrbCanvas(clock: clock, orb: style.orb, state: isStill ? state : state.withoutLevel, colors: style.colors, shape: style.orbShape, size: size,
                          onDark: colorScheme == .dark, still: reduceMotion || isStill, showsSign: showsSign, hasLabel: hasLabel, pace: pace) { pace = $0 }
                    .equatable()
                    .allowsHitTesting(false)
            }
            .contentShape(Circle())
            .onChange(of: state) { pace = clock.pace }
    }
}

/// Redrawn by its timeline, or when something other than the voice level changes.
private struct OrbCanvas: View, Equatable {
    let clock: OrbClock
    let orb: AppearanceStyle.Orb
    let state: OrbState
    let colors: PaletteColors
    let shape: AppearanceStyle.OrbShape
    let size: CGFloat
    let onDark: Bool
    let still: Bool
    let showsSign: Bool
    let hasLabel: Bool
    let pace: OrbClock.Pace
    let setPace: (OrbClock.Pace) -> Void

    nonisolated static func == (a: OrbCanvas, b: OrbCanvas) -> Bool {
        a.orb == b.orb && a.state == b.state && a.colors == b.colors && a.shape == b.shape && a.size == b.size
            && a.onDark == b.onDark && a.still == b.still && a.showsSign == b.showsSign && a.hasLabel == b.hasLabel && a.pace == b.pace
    }

    var body: some View {
        let side = size + 2 * OrbDrawing.margin(size: size)
        TimelineView(.animation(minimumInterval: pace == .calm ? 1.0 / 30 : nil, paused: pace == .rest)) { timeline in
            Canvas { context, area in
                var (pose, colors) = clock.frame(at: timeline.date)
                if !showsSign { pose.signs = pose.signs.map { _ in 0 } }
                OrbDrawing(pose: pose, colors: colors, shape: shape, size: size, onDark: onDark)
                    .draw(in: context, center: CGPoint(x: area.width / 2, y: area.height / 2))
                OrbView.drawnFrames += 1
                let next = clock.pace
                if next != pace { DispatchQueue.main.async { setPace(next) } }
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// Holds the motion between frames. Nothing observes it: the timeline asks for a frame, and `pace` says whether to go on.
final class OrbClock {
    enum Pace { case rest, full, calm }

    private(set) var pace = Pace.rest
    private var motion: OrbMotion?
    private var stillPose: OrbPose?
    /// Where an orb in motion will stop.
    private var landing: OrbMotion?
    private var last: Date?
    /// A new palette flows in from the colors on screen.
    private var shown: PaletteColors?, from: PaletteColors?, to: PaletteColors?
    private var blend = 1.0
    private static let blendTime = 0.25

    func follow(orb: AppearanceStyle.Orb, state: OrbState, colors: PaletteColors, still: Bool, keepsLevel: Bool, flowsColor: Bool = true,
                hasLabel: Bool = false) {
        if motion == nil { motion = OrbMotion(orb: orb, state: state, hasLabel: hasLabel); shown = colors; to = colors }
        if motion?.orb != orb { motion?.change(to: orb); wake() }
        if motion?.state != state { motion?.change(to: state); wake() }
        if motion?.hasLabel != hasLabel { motion?.change(hasLabel: hasLabel); wake() }
        if to != colors {
            if flowsColor {
                (from, to, blend) = (shown, colors, 0)
                wake()
            } else {
                (shown, to, blend) = (colors, colors, 1)
            }
        }
        landing = nil
        if still, keepsLevel, stillPose == nil, pace != .rest {
            landing = OrbMotion(orb: orb, state: state, hasLabel: hasLabel)
        } else if still {
            let settled = OrbMotion(orb: orb, state: state, hasLabel: hasLabel)
            stillPose = keepsLevel ? settled.pose : OrbMotion.still(orb: orb, state: state, hasLabel: hasLabel)
            motion = settled
            // Without Reduce Motion a still orb takes a new color like the others.
            if !keepsLevel { shown = colors; blend = 1 }
            if blend >= 1 { pace = .rest }
        } else if stillPose != nil {
            stillPose = nil
            wake()
        } else if state == .thinking, pace == .rest {
            wake()
        }
    }

    private func wake() {
        guard pace == .rest else { return }
        pace = .full
        last = nil
    }

    func frame(at date: Date) -> (OrbPose, PaletteColors) {
        let colors = shown ?? AppearanceStyle().colors
        guard pace != .rest, var motion else { return (stillPose ?? motion?.pose ?? OrbPose(), colors) }
        // The first frame after a rest has no frame before it to measure from.
        let dt = last.map { max(0, date.timeIntervalSince($0)) } ?? 1.0 / 120
        last = date
        var moves = false
        if stillPose == nil {
            moves = motion.step(dt)
            if let landing, !moves || landing.pose.isNearly(motion.pose) {
                (motion, stillPose, moves) = (landing, landing.pose, false)
                self.landing = nil
            } else if landing != nil {
                moves = true
            }
            self.motion = motion
        }
        if blend < 1, let from, let to {
            blend = min(1, blend + min(dt, OrbMotion.longestStep) / Self.blendTime)
            shown = blend < 1 ? from.mixed(with: to, by: blend * blend * (3 - 2 * blend)) : to
            if blend < 1 { moves = true }
        }
        pace = !moves ? .rest : motion.isLongWait ? .calm : .full
        return (stillPose ?? motion.pose, shown ?? colors)
    }
}

private extension OrbPose {
    /// Whether the eye would miss a jump from one to the other: about a point at the size of a card.
    func isNearly(_ other: OrbPose) -> Bool {
        abs(tilt - other.tilt) < 1 && abs(shift - other.shift) < 8 && abs(crest - other.crest) < 0.04 && abs(level - other.level) < 0.02
            && abs(stretchX - other.stretchX) < 0.01 && abs(stretchY - other.stretchY) < 0.01 && abs(turnX - other.turnX) < 0.04
            && abs(turnY - other.turnY) < 0.04 && abs(droplet - other.droplet) < 0.03 && abs(wobble - other.wobble) < 0.01
            && (droplet < OrbPose.faintest || cos(orbit - other.orbit) > 0.9985)
    }
}

private extension OrbState {
    var withoutLevel: OrbState { if case .listening = self { return .listening(level: 0) } else { return self } }
}
