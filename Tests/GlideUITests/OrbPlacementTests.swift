import AppKit
import XCTest
import GlideCore
@testable import Glide

/// Where the orb, its label and its bubble stand. Pure geometry, no windows.
@MainActor
final class OrbPlacementTests: XCTestCase {
    private let laptop = OrbScreen(id: "laptop", frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                   visible: CGRect(x: 0, y: 60, width: 1512, height: 889), notch: 664...848, notchHeight: 32)
    private let ball = OrbBody(size: 44)
    private let monitor = OrbScreen(id: "monitor", frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
                                    visible: CGRect(x: 1512, y: 0, width: 2560, height: 1415))

    func testHomeIsRightUnderTheNotch() {
        let home = OrbPlacement.home(ball, on: laptop)
        XCTAssertEqual(home.x, 756)
        XCTAssertEqual(home.y + 22, laptop.visible.maxY - OrbPlacement.edge)
    }

    func testHomeStaysUnderTheNotchWhenTheMenuBarHides() {
        let hidden = OrbScreen(id: "laptop", frame: laptop.frame, visible: laptop.frame, notch: 664...848, notchHeight: 32)
        XCTAssertEqual(OrbPlacement.home(ball, on: hidden).y + 22, 982 - 32 - OrbPlacement.edge)
    }

    func testHomeWithoutANotchIsTheTopCenterUnderTheMenuBar() {
        let home = OrbPlacement.home(OrbBody(size: 64), on: monitor)
        XCTAssertEqual(home.x, monitor.frame.midX)
        XCTAssertEqual(home.y + 32, 1415 - OrbPlacement.edge)
    }

    func testTheOrbAndItsStopStayInsideTheVisibleFrame() {
        for size in [CGFloat(28), 44, 64] {
            for point in [CGPoint(x: -900, y: -900), CGPoint(x: 9000, y: 9000), CGPoint(x: -900, y: 9000), CGPoint(x: 9000, y: -900)] {
                let center = OrbPlacement.clamp(point, OrbBody(size: size), on: laptop)
                let side = OrbBody(size: size).side
                let whole = CGRect(x: center.x - side, y: center.y - size / 2, width: 2 * side, height: size)
                XCTAssertTrue(laptop.visible.contains(whole), "\(size) \(point)")
            }
        }
    }

    func testStopStandsOutsideTheWidestShapeOfEachOrb() {
        XCTAssertGreaterThanOrEqual(OrbBody(size: 44, orb: .clasp).reach * 2, 44 * 1.54 - 0.001)
        for orb in AppearanceStyle.Orb.allCases {
            for size in [CGFloat(28), 44, 64] {
                let body = OrbBody(size: size, orb: orb), window = OrbStage.windowSize(body), margin = OrbView.margin(size: size)
                XCTAssertGreaterThanOrEqual(window.width, max(2 * body.side, size + 2 * margin), "\(orb) \(size)")
                XCTAssertGreaterThanOrEqual(window.height, size + 2 * margin, "\(orb) \(size)")
            }
        }
    }

    func testAPlaceIsRememberedForEachDisplayAndSurvivesAResize() throws {
        var places = OrbPlaces()
        let left = places.put(CGPoint(x: 300, y: 400), on: laptop, ball)
        let right = places.put(CGPoint(x: 3000, y: 200), on: monitor, ball)
        let read = try JSONDecoder().decode(OrbPlaces.self, from: JSONEncoder().encode(places))
        XCTAssertEqual(read.screen(in: [laptop, monitor])?.id, "monitor")
        XCTAssertEqual(read.center(on: monitor, ball).x, right.x, accuracy: 0.001)
        XCTAssertEqual(read.center(on: laptop, ball).x, left.x, accuracy: 0.001)

        // The monitor is unplugged: the laptop's own place. Plugged in again: back there.
        XCTAssertEqual(read.screen(in: [laptop])?.id, "laptop")
        XCTAssertEqual(read.screen(in: [laptop, monitor])?.id, "monitor")

        // Another resolution keeps the same part of the screen.
        let half = OrbScreen(id: "laptop", frame: CGRect(x: 0, y: 0, width: 756, height: 491), visible: CGRect(x: 0, y: 0, width: 756, height: 458))
        let moved = read.center(on: half, ball)
        XCTAssertTrue(half.visible.contains(moved))
        XCTAssertLessThan(moved.x, half.frame.midX)
    }

    func testADropNearHomeGoesHomeAndForgetsThePlace() {
        var places = OrbPlaces()
        _ = places.put(CGPoint(x: 300, y: 400), on: laptop, ball)
        XCTAssertNotNil(places.places["laptop"])
        let home = OrbPlacement.home(ball, on: laptop)
        XCTAssertEqual(places.put(CGPoint(x: home.x + 20, y: home.y - 20), on: laptop, ball), home)
        XCTAssertNil(places.places["laptop"])
        XCTAssertEqual(places.last, "laptop")
    }

    func testTheScreenUnderAPoint() {
        XCTAssertEqual(OrbPlacement.screen(at: CGPoint(x: 1600, y: 700), in: [laptop, monitor])?.id, "monitor")
        XCTAssertEqual(OrbPlacement.screen(at: CGPoint(x: -50, y: 700), in: [laptop, monitor])?.id, "laptop")
        XCTAssertNil(OrbPlacement.screen(at: .zero, in: []))
    }

    func testTheBubbleHangsUnderTheOrbAndStaysOnTheScreen() {
        func bubble(_ x: CGFloat, _ y: CGFloat) -> OrbPlacement.Bubble {
            OrbPlacement.bubble(at: CGPoint(x: x, y: y), body: ball, width: 340, visible: laptop.visible)
        }
        let middle = bubble(756, 900)
        XCTAssertEqual(middle.side, .below)
        XCTAssertEqual(middle.topLeft, CGPoint(x: 586, y: 868))
        XCTAssertEqual(bubble(70, 900).topLeft.x, 8)

        // Near the bottom there is no room to grow down: beside the orb, away from Stop when it fits.
        let low = bubble(700, 95)
        XCTAssertEqual(low.side, .right)
        XCTAssertGreaterThanOrEqual(low.maxHeight, OrbPlacement.bubbleReserve)
        let corner = bubble(1480, 95)
        XCTAssertEqual(corner.side, .left)
        XCTAssertLessThanOrEqual(corner.topLeft.x + 340, 1480 - ball.side)
    }

    func testTheLabelStaysOnTheScreen() {
        let free = OrbPlacement.label(orb: CGRect(x: 700, y: 500, width: 44, height: 44), width: 120, height: 28, visible: laptop.visible)
        XCTAssertEqual(free.shift, 0)
        XCTAssertFalse(free.above)
        let corner = OrbPlacement.label(orb: CGRect(x: 1460, y: 68, width: 44, height: 44), width: 120, height: 28, visible: laptop.visible)
        XCTAssertLessThan(corner.shift, 0)
        XCTAssertTrue(corner.above)
    }

    func testTheBarOpensUnderAnOrbAtHomeAndIgnoresOneElsewhere() {
        let home = OrbPlacement.home(ball, on: laptop)
        let orb = CGRect(x: home.x - 22, y: home.y - 22, width: 44, height: 44)
        let bar = CommandBarAnchor.center.frame(size: CGSize(width: 520, height: 52), in: OrbPlacement.barArea(laptop.visible, orb: orb, anchor: .center))
        XCTAssertLessThan(bar.maxY, orb.minY)
        XCTAssertEqual(OrbPlacement.barArea(laptop.visible, orb: orb, anchor: .trailing), laptop.visible)
        XCTAssertEqual(OrbPlacement.barArea(laptop.visible, orb: orb.offsetBy(dx: 0, dy: -400), anchor: .center), laptop.visible)
        XCTAssertEqual(OrbPlacement.barArea(laptop.visible, orb: nil, anchor: .center), laptop.visible)
    }

    func testTheSpringArrivesAndRests() {
        var spring = OrbSpring(value: 0, velocity: 900, target: 200)
        var steps = 0
        while !spring.isSettled, steps < 600 { spring.step(1.0 / 60); steps += 1 }
        XCTAssertLessThan(steps, 90, "settles within a second and a half")
        XCTAssertEqual(spring.value, 200, accuracy: 0.3)
    }
}
