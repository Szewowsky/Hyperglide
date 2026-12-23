import XCTest
@testable import GlideCore

final class OrbMotionTests: XCTestCase {
    private typealias Orb = AppearanceStyle.Orb
    private let states: [OrbState] = [.idle, .listening(level: 0.7), .thinking, .acting, .asking, .answering, .done, .muted, .failed, .stopped]
    private let frame = 1.0 / 60

    /// Steps until nothing moves and returns the seconds it took, or nil after `limit`.
    private func settle(_ motion: inout OrbMotion, limit: Double = 4) -> Double? {
        for count in 0..<Int(limit / frame) where !motion.step(frame) { return Double(count) * frame }
        return nil
    }

    func testEveryStateButThinkingComesToRestSoon() throws {
        for orb in Orb.allCases {
            for state in states where state != .thinking {
                // With a voice the drop's edge and the clasp's line keep flowing.
                if state.isSameKind(as: .listening(level: 0)), orb == .drop || orb == .clasp { continue }
                var motion = OrbMotion(orb: orb, state: .thinking)
                for _ in 0..<40 { motion.step(frame) }
                motion.change(to: state)
                XCTAssertTrue(motion.step(frame), "\(orb) \(state) starts moving")
                let time = try XCTUnwrap(settle(&motion), "\(orb) \(state) never rests")
                XCTAssertLessThan(time, 2, "\(orb) \(state)")
                let pose = motion.pose
                XCTAssertFalse(motion.step(frame))
                XCTAssertEqual(motion.pose.crest, pose.crest, "\(orb) \(state) stays where it is")
            }
        }
    }

    func testAnOrbStartsAtRestInItsState() {
        for orb in Orb.allCases {
            for state in states where state != .thinking && !state.isSameKind(as: .listening(level: 0)) {
                var motion = OrbMotion(orb: orb, state: state)
                XCTAssertFalse(motion.step(frame), "\(orb) \(state)")
            }
        }
    }

    func testThinkingNeverRestsAndSlowsDownAfterSixSeconds() {
        for orb in Orb.allCases {
            var motion = OrbMotion(orb: orb, state: .idle)
            motion.change(to: .thinking)
            func phaseGained(in seconds: Double) -> Double {
                let before = motion.pose.phase
                for _ in 0..<Int(seconds * 60) { XCTAssertTrue(motion.step(frame)) }
                return motion.pose.phase - before
            }
            XCTAssertEqual(phaseGained(in: 5), 5, accuracy: 0.05)
            XCTAssertFalse(motion.isLongWait)
            _ = phaseGained(in: 3)
            XCTAssertTrue(motion.isLongWait)
            XCTAssertEqual(phaseGained(in: 2), 0.64, accuracy: 0.05)
        }
    }

    /// The parts of a pose that are drawn, in comparable units.
    private func parts(_ pose: OrbPose) -> [Double] {
        [pose.crest, pose.shift / 165, pose.tilt / 11, pose.stretchX, pose.stretchY, pose.lift, pose.scale, pose.turnX, pose.turnY, pose.spark,
         pose.gap, pose.dim, pose.level, pose.liquid, pose.wobble, pose.droplet, pose.corners, pose.open, pose.line, pose.lineStart, pose.lineEnd]
            + pose.signs
    }

    func testAChangeMidwayNeverJumps() {
        for orb in Orb.allCases {
            var motion = OrbMotion(orb: orb, state: .idle)
            var random = SystemRandomNumberGenerator()
            for turn in 0..<60 {
                let next = states[(turn * 7 + 1) % states.count]
                let before = parts(motion.pose)
                motion.change(to: next)
                XCTAssertEqual(parts(motion.pose), before, "\(orb): the change itself moves nothing")
                for _ in 0..<Int.random(in: 1...25, using: &random) {
                    let before = parts(motion.pose)
                    motion.step(1.0 / 120)
                    for (index, (a, b)) in zip(before, parts(motion.pose)).enumerated() {
                        XCTAssertLessThan(abs(a - b), 0.34, "\(orb) to \(next), part \(index)")
                    }
                }
            }
        }
    }

    func testChangingTheOrbLiveSettlesInTheNewOne() throws {
        for (from, to) in zip(Orb.allCases, Orb.allCases.dropFirst() + [.wave]) {
            var motion = OrbMotion(orb: from, state: .answering)
            let before = parts(motion.pose)
            motion.change(to: to)
            XCTAssertEqual(parts(motion.pose), before)
            _ = try XCTUnwrap(settle(&motion))
            for (a, b) in zip(parts(motion.pose), parts(OrbMotion(orb: to, state: .answering).pose)) { XCTAssertEqual(a, b, accuracy: 0.001) }
        }
    }

    func testTheVoiceRisesFastFallsSlowlyAndIgnoresNoise() {
        var motion = OrbMotion(orb: .wave, state: .listening(level: 0))
        motion.change(to: .listening(level: 0.04))
        for _ in 0..<30 { motion.step(frame) }
        XCTAssertEqual(motion.pose.level, 0, "room noise")

        motion.change(to: .listening(level: 1))
        for _ in 0..<6 { motion.step(frame) }
        XCTAssertGreaterThan(motion.pose.level, 0.9)
        motion.change(to: .listening(level: 0))
        for _ in 0..<6 { motion.step(frame) }
        XCTAssertGreaterThan(motion.pose.level, 0.45)
        XCTAssertNotNil(settle(&motion), "silence rests")
        XCTAssertEqual(motion.pose.level, 0)

        motion.change(to: .listening(level: .nan))
        motion.step(frame)
        XCTAssertEqual(motion.pose.level, 0)
    }

    func testAStallOrABackwardClockDoesNotBreakTheMotion() {
        for orb in Orb.allCases {
            var motion = OrbMotion(orb: orb, state: .idle)
            for state in states {
                motion.change(to: state)
                for dt in [30, -5, 0.2, 0, 1e-6] { motion.step(dt) }
                for part in parts(motion.pose) { XCTAssertTrue(part.isFinite && abs(part) < 3, "\(orb) \(state)") }
            }
        }
    }

    func testTheStillPoseIsFixedAndEachStateDiffers() {
        for orb in Orb.allCases {
            let poses = states.map { OrbMotion.still(orb: orb, state: $0) }
            XCTAssertEqual(poses, states.map { OrbMotion.still(orb: orb, state: $0) })
            for (index, pose) in poses.enumerated() { XCTAssertFalse(poses[..<index].contains(pose), "\(orb) \(states[index])") }
            XCTAssertEqual(OrbMotion.still(orb: orb, state: .listening(level: 0)), OrbMotion.still(orb: orb, state: .listening(level: 1)))
        }
    }

    private func shown(_ motion: OrbMotion, _ sign: OrbSign) -> Double {
        let size = motion.pose.signs[sign.rawValue]
        return size > OrbPose.faintest ? min(1, size) * motion.pose.signOpacity[sign.rawValue] : 0
    }

    func testALabelTakesOverTheSignButNotAQuestionOrAWarning() throws {
        var motion = OrbMotion(orb: .buddy, state: .thinking)
        motion.change(hasLabel: true)
        for _ in 0..<15 { motion.step(1.0 / 120) }
        XCTAssertLessThan(shown(motion, .dots), 0.03, "gone in about 120 ms")
        motion.change(hasLabel: false)
        for _ in 0..<30 { motion.step(1.0 / 120) }
        XCTAssertEqual(shown(motion, .dots), 1, accuracy: 0.001)

        for orb in Orb.allCases {
            for state in states where state != .idle {
                let sign = try XCTUnwrap(OrbSign(state)), stays = sign.staysBesideLabel(on: orb)
                var motion = OrbMotion(orb: orb, state: .idle, hasLabel: false)
                // The label and the state come and go together: the sign must not flash on the way in or out.
                motion.change(to: state)
                motion.change(hasLabel: true)
                var brightest = 0.0
                for _ in 0..<120 { motion.step(1.0 / 120); brightest = max(brightest, shown(motion, sign)) }
                if stays { XCTAssertGreaterThan(brightest, 0.95, "\(orb) \(state)") } else { XCTAssertEqual(brightest, 0, "\(orb) \(state)") }
                motion.change(to: .idle)
                motion.change(hasLabel: false)
                if !stays { for _ in 0..<60 { motion.step(1.0 / 120); XCTAssertEqual(shown(motion, sign), 0, "\(orb) \(state)") } }
                XCTAssertNotNil(settle(&motion))
                // With the bar open there is no label, and the orb shows every sign again.
                motion.change(to: state)
                for _ in 0..<120 { motion.step(1.0 / 120) }
                XCTAssertGreaterThan(shown(motion, sign), 0.95, "\(orb) \(state)")
            }
            XCTAssertTrue(OrbSign.question.staysBesideLabel(on: orb) && OrbSign.warning.staysBesideLabel(on: orb))
        }
    }

    func testEveryStateButIdleHasItsOwnSign() {
        XCTAssertNil(OrbSign(.idle))
        let signs = states.compactMap(OrbSign.init)
        XCTAssertEqual(signs.count, OrbSign.allCases.count)
        XCTAssertEqual(Set(signs).count, signs.count)
    }
}
