import Foundation

/// A value pulled to its target. A new target keeps the velocity, so a move can be interrupted midway without a jump.
public struct Spring: Equatable, Sendable {
    public var value: Double
    public var velocity = 0.0
    public var target: Double

    public init(_ value: Double) { self.value = value; target = value }

    /// `response` is the period in seconds and `damping` the fraction, as in SwiftUI's springs.
    public mutating func step(_ dt: Double, response: Double, damping: Double) {
        guard dt > 0 else { return }
        let omega = 2 * Double.pi / response
        let count = max(1, Int((dt / 0.004).rounded(.up)))
        let h = dt / Double(count)
        for _ in 0..<count {
            velocity += (omega * omega * (target - value) - 2 * damping * omega * velocity) * h
            value += velocity * h
        }
    }

    public func rests(within tolerance: Double) -> Bool {
        abs(target - value) < tolerance && abs(velocity) < tolerance * 12
    }

    public mutating func jump() { value = target; velocity = 0 }
}

/// The mark that tells a state without color.
public enum OrbSign: Int, CaseIterable, Sendable {
    case microphone, dots, pointer, question, lines, check, warning, square, muted

    public init?(_ state: OrbState) {
        switch state {
        case .idle: return nil
        case .listening: self = .microphone
        case .thinking: self = .dots
        case .acting: self = .pointer
        case .asking: self = .question
        case .answering: self = .lines
        case .done: self = .check
        case .muted: self = .muted
        case .failed: self = .warning
        case .stopped: self = .square
        }
    }

    /// Whether it stays on the orb while a label next to it names the state: a question and a warning do, and so does
    /// everything an open clasp holds inside.
    public func staysBesideLabel(on orb: AppearanceStyle.Orb) -> Bool {
        switch self {
        case .question, .warning: return true
        case .square, .muted: return false
        default: return orb == .clasp
        }
    }
}

/// Everything the drawing needs to know about one moment. Lengths are fractions of the orb's size, except `shift`, which is
/// in the logo's 1024-unit grid.
public struct OrbPose: Equatable, Sendable {
    /// The crossbar's hump: 1 is the logo, 0 flat, below 0 a smile. `shift` moves it sideways.
    public var crest = 1.0, shift = 0.0
    public var tilt = 0.0, stretchX = 1.0, stretchY = 1.0, lift = 0.0, scale = 1.0
    /// Where the ball looks: the ribbons slide over it as if it turned.
    public var turnX = 0.0, turnY = 0.0
    public var spark = 1.0
    /// How far the crossbar is broken, and how faded the ribbons are.
    public var gap = 0.0, dim = 0.0
    public var level = 0.0
    /// The liquid edge: how much of it there is, its clock, the wobble, and the droplet with its place on the orbit.
    public var liquid = 0.0, time = 0.0, wobble = 0.0, droplet = 0.0, orbit = OrbPose.restingOrbit
    /// The viewfinder corners: strength, distance from the center, and the light running around them.
    public var corners = 0.0, reach = 0.58, chase = 0.0, phase = 0.0
    /// The clasp: 0 closed, 1 open, and the line under its sign.
    public var open = 0.0, line = 0.0, lineStart = 0.0, lineEnd = 1.0
    /// The size of each sign, by `OrbSign.rawValue`.
    public var signs = [Double](repeating: 0, count: OrbSign.allCases.count)
    public var signOpacity = [Double](repeating: 1, count: OrbSign.allCases.count)

    static let restingOrbit = -0.75
    /// Parts weaker than this are not drawn.
    public static let faintest = 0.02

    public init() {}

    /// The drop's edge at `angle`: how much farther than the plain circle it is.
    public func swell(at angle: Double) -> Double {
        guard liquid > 0.001 else { return 0 }
        var swell = wobble * cos(2 * angle) + level * (0.1 * sin(2 * angle + time * 4.6) + 0.065 * sin(3 * angle - time * 6.3))
        if droplet > 0.01 {
            let away = atan2(sin(angle - orbit), cos(angle - orbit))
            swell += droplet * 0.075 * exp(-(away * away) / 0.16)
        }
        return swell * liquid
    }
}

/// Moves the orb between its states. Pure: the caller brings the time.
public struct OrbMotion: Sendable {
    public private(set) var orb: AppearanceStyle.Orb
    public private(set) var state: OrbState

    private var crest = Spring(1), shift = Spring(0), tilt = Spring(0), stretchX = Spring(1), stretchY = Spring(1), lift = Spring(0)
    private var scale = Spring(1), turnX = Spring(0), turnY = Spring(0), spark = Spring(1), gap = Spring(0), dim = Spring(0)
    private var liquid = Spring(0), wobble = Spring(0), droplet = Spring(0)
    private var corners = Spring(0), reach = Spring(0.58), chase = Spring(0)
    private var open = Spring(0), line = Spring(0), lineStart = Spring(0), lineEnd = Spring(1)
    private var signs = [Spring](repeating: Spring(0), count: OrbSign.allCases.count)
    private var signOpacity = [Double](repeating: 1, count: OrbSign.allCases.count)
    /// A label names the state: its sign would only repeat it.
    public private(set) var hasLabel: Bool

    private var level = 0.0
    /// Seconds in this state, and the same slowed down after a long wait.
    private var held = 0.0, phase = 0.0
    private var time = 0.0, orbit = OrbPose.restingOrbit

    /// Longest step taken at once: after a stall the orb goes on from where it was.
    public static let longestStep = 0.05
    static let noiseFloor = 0.05
    /// The voice level a still orb shows while it listens.
    static let stillLevel = 0.42

    /// Starts settled in `state`.
    public init(orb: AppearanceStyle.Orb, state: OrbState, hasLabel: Bool = false) {
        self.orb = orb
        self.state = state
        self.hasLabel = hasLabel
        settle()
    }

    /// The pose for Reduce Motion: the state's shape, always the same.
    public static func still(orb: AppearanceStyle.Orb, state: OrbState, hasLabel: Bool = false) -> OrbPose {
        var motion = OrbMotion(orb: orb, state: state, hasLabel: hasLabel)
        if case .listening = state { motion.state = .listening(level: stillLevel / (1 - noiseFloor) + noiseFloor); motion.settle() }
        return motion.pose
    }

    private mutating func settle() {
        phase = 0.5
        level = heard
        aim()
        forEachSpring { spring, _, _, _ in spring.jump() }
        for sign in OrbSign.allCases { signOpacity[sign.rawValue] = opacity(of: sign) }
        if state == .thinking, orb == .frame { phase = 0 }
    }

    // MARK: Changes

    public mutating func change(to next: OrbState) {
        let before = state
        state = next
        guard !before.isSameKind(as: next) else { return aim() }
        held = 0
        phase = 0
        switch (next, orb) {
        case (.done, .buddy): lift.velocity = -5.2
        case (.done, .drop): wobble.velocity = 2.4
        case (.done, .wave): crest.velocity = 9
        case (.done, .frame): reach.velocity = -7
        case (.done, .clasp): scale.velocity = 1.1
        case (.listening, .buddy): tilt.velocity = -150
        default: break
        }
        aim()
    }

    public mutating func change(to next: AppearanceStyle.Orb) {
        orb = next
        aim()
    }

    public mutating func change(hasLabel next: Bool) { hasLabel = next }

    // MARK: Time

    /// Moves everything by `dt` seconds and tells whether another frame would look different.
    @discardableResult
    public mutating func step(_ dt: Double) -> Bool {
        let dt = min(max(dt, 0), Self.longestStep)
        held += dt
        time += dt
        let pace = 1 + (0.32 - 1) * min(max((held - 6) / 1.2, 0), 1)
        phase += dt * pace
        orbit = state == .thinking || droplet.value > 0.01 ? orbit + dt * 2.7 * pace : OrbPose.restingOrbit

        let heard = self.heard
        level += (heard - level) * (1 - exp(-dt * (heard > level ? 26 : isListening ? 7 : 12)))
        var moves = state == .thinking
        if abs(heard - level) < 0.002 { level = heard } else { moves = true }
        // The drop's edge and the clasp's line keep flowing for as long as there is a voice.
        if level > 0, orb == .drop || orb == .clasp { moves = true }

        aim()
        if fadeSigns(dt) { moves = true }
        forEachSpring { spring, response, damping, tolerance in
            spring.step(dt, response: response, damping: damping)
            if spring.rests(within: tolerance) { spring.jump() } else { moves = true }
        }
        return moves
    }

    private func opacity(of sign: OrbSign) -> Double { hasLabel && !sign.staysBesideLabel(on: orb) ? 0 : 1 }

    /// Fades the signs a label replaces, in about 120 ms.
    private mutating func fadeSigns(_ dt: Double) -> Bool {
        let current = OrbSign(state)
        var moves = false
        for sign in OrbSign.allCases {
            let index = sign.rawValue, target = opacity(of: sign), left = target - signOpacity[index]
            guard left != 0 else { continue }
            if signs[index].value < OrbPose.faintest || abs(left) < 0.02 {
                signOpacity[index] = target
            } else if left < 0 || sign == current {
                signOpacity[index] += left * (1 - exp(-dt / 0.03))
                moves = true
            } // A sign on its way out never lights up again.
        }
        return moves
    }

    /// A long wait: the motion may be drawn less often.
    public var isLongWait: Bool { held > 5 && (isListening || state == .thinking) }

    public var pose: OrbPose {
        var pose = OrbPose()
        pose.crest = crest.value; pose.shift = shift.value
        pose.tilt = tilt.value; pose.stretchX = stretchX.value; pose.stretchY = stretchY.value
        pose.lift = lift.value; pose.scale = scale.value
        pose.turnX = turnX.value; pose.turnY = turnY.value
        pose.spark = spark.value; pose.gap = gap.value; pose.dim = dim.value; pose.level = level
        pose.liquid = liquid.value; pose.time = time; pose.wobble = wobble.value
        pose.droplet = droplet.value; pose.orbit = orbit
        pose.corners = corners.value; pose.reach = reach.value; pose.chase = chase.value; pose.phase = phase
        pose.open = open.value; pose.line = line.value; pose.lineStart = lineStart.value; pose.lineEnd = lineEnd.value
        pose.signs = signs.map { max(0, $0.value) }
        pose.signOpacity = signOpacity
        return pose
    }

    private var isListening: Bool { if case .listening = state { return true } else { return false } }

    /// The voice without the room's noise.
    private var heard: Double {
        guard case .listening(let raw) = state, raw.isFinite else { return 0 }
        return max(0, min(raw, 1) - Self.noiseFloor) / (1 - Self.noiseFloor)
    }

    // MARK: Targets

    private mutating func aim() {
        var pose = OrbPose()
        let buddy = orb == .buddy, frame = orb == .frame, drop = orb == .drop
        switch state {
        case .idle: break
        case .listening:
            pose.crest = frame || drop ? 1 : 0.78 + level * 2.05
            if buddy { pose.tilt = -11; pose.stretchY = 1 + level * 0.07; pose.stretchX = 1 - level * 0.03 }
        case .thinking:
            pose.crest = 1.02
            pose.shift = frame || drop || orb == .clasp ? 0 : 140 * sin(phase * 3.1)
            if drop { pose.droplet = 1 }
            if buddy { pose.shift *= 0.5; pose.tilt = 9 + 4 * sin(phase * 1.55); pose.turnX = 0.55; pose.turnY = -0.75 }
        case .acting:
            pose.crest = frame ? 1 : 0.62
            pose.shift = frame ? 0 : 40
            pose.spark = 0
            if buddy { pose.stretchX = 1.03; pose.stretchY = 0.94; pose.turnX = -0.75; pose.turnY = 0.8; pose.tilt = -5 }
        case .asking: pose.crest = frame || buddy ? 1 : 1.2
        case .answering:
            pose.crest = 0.9
            pose.spark = 0.25
            if buddy { pose.turnY = 0.85; pose.tilt = 3 }
        case .done: pose.crest = buddy ? -0.62 : 1.28
        case .muted: pose.crest = 0.1; pose.spark = 0.2; pose.dim = 0.25
        case .failed:
            pose.gap = 1
            pose.crest = 0.55
            if buddy { pose.tilt = 11; pose.stretchY = 0.93; pose.stretchX = 1.04 }
        case .stopped:
            pose.crest = 0.3; pose.dim = 0.62; pose.spark = 0
            if buddy { pose.stretchY = 0.92; pose.stretchX = 1.05 }
        }
        crest.target = pose.crest; shift.target = pose.shift; tilt.target = pose.tilt
        stretchX.target = pose.stretchX; stretchY.target = pose.stretchY
        turnX.target = pose.turnX; turnY.target = pose.turnY
        spark.target = pose.spark; gap.target = pose.gap; dim.target = pose.dim
        droplet.target = pose.droplet; liquid.target = drop ? 1 : 0

        aimCorners()
        aimClasp()
        let sign = OrbSign(state)
        for index in signs.indices { signs[index].target = index == sign?.rawValue ? 1 : 0 }
    }

    private mutating func aimCorners() {
        // Just far enough for the lower right corner to stay clear of the sign.
        let strength: Double, distance: Double
        switch state {
        case .listening, .thinking: (strength, distance) = (0.8, 0.605)
        case .acting: (strength, distance) = (1, 0.605)
        case .answering: (strength, distance) = (0.8, 0.605)
        case .done: (strength, distance) = (1, 0.595)
        default: (strength, distance) = (0, 0.58)
        }
        corners.target = orb == .frame ? strength : 0
        reach.target = distance
        chase.target = state == .thinking ? 1 : 0
        // Corners that come from nothing close in from outside.
        if corners.target > 0, corners.value < OrbPose.faintest { reach.value = distance * 1.35 + 0.1; reach.velocity = 0 }
    }

    private mutating func aimClasp() {
        let opens: Bool, underlined: Bool
        switch state {
        case .idle, .muted, .stopped: (opens, underlined) = (false, false)
        case .asking, .answering: (opens, underlined) = (true, false)
        default: (opens, underlined) = (true, true)
        }
        open.target = orb == .clasp && opens ? 1 : 0
        line.target = orb == .clasp && underlined ? 1 : 0
        let run = state == .thinking ? 0.38 + 0.38 * sin(phase * 3.1) : 0
        lineStart.target = run
        lineEnd.target = state == .thinking ? run + 0.24 : 1
    }

    // MARK: Springs

    /// Response, damping and the distance that can no longer be seen, for each spring of this orb.
    private mutating func forEachSpring(_ body: (inout Spring, Double, Double, Double) -> Void) {
        let response: Double, damping: Double
        switch orb {
        case .wave: (response, damping) = (0.36, 0.82)
        case .drop: (response, damping) = (0.42, 0.68)
        case .buddy: (response, damping) = (0.34, 0.64)
        case .clasp: (response, damping) = (0.32, 0.90)
        case .frame: (response, damping) = (0.28, 0.86)
        }
        body(&crest, isListening ? 0.16 : response, damping, 0.002)
        body(&shift, response, damping, 0.3)
        body(&tilt, response, damping, 0.04)
        body(&lift, response, damping, 0.001)
        body(&stretchX, response, damping, 0.002)
        body(&stretchY, response, damping, 0.002)
        body(&turnX, response, damping, 0.002)
        body(&turnY, response, damping, 0.002)
        body(&gap, response, damping, 0.002)
        body(&droplet, response, damping, 0.002)
        body(&spark, response, 1, 0.002)
        body(&dim, response, 1, 0.002)
        body(&scale, 0.2, 0.62, 0.002)
        body(&wobble, 0.32, 0.48, 0.0015)
        body(&liquid, 0.3, 1, 0.002)
        body(&reach, response, damping, 0.001)
        body(&corners, 0.16, 1, 0.004)
        body(&chase, 0.2, 1, 0.004)
        body(&open, 0.262, 0.9, 0.001)
        body(&line, 0.2, 1, 0.004)
        body(&lineStart, 0.2, 1, 0.002)
        body(&lineEnd, 0.2, 1, 0.002)
        for index in signs.indices { body(&signs[index], 0.28, 0.68, 0.004) }
    }
}

extension OrbState {
    /// The same state, whatever the voice level.
    public func isSameKind(as other: OrbState) -> Bool {
        if case .listening = self, case .listening = other { return true }
        return self == other
    }
}
