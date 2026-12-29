import AppKit
import GlideCore

/// A display as the orb sees it.
struct OrbScreen: Equatable {
    /// Stays the same after a restart or after the monitor was unplugged for a while.
    let id: String
    let frame: CGRect
    /// Without the menu bar, the notch and the Dock.
    let visible: CGRect
    /// The middle of the notch, or of the screen without one.
    let topCenterX: CGFloat

    init(id: String, frame: CGRect, visible: CGRect, notch: ClosedRange<CGFloat>? = nil, notchHeight: CGFloat = 0) {
        self.id = id
        self.frame = frame
        // With a hidden menu bar the visible frame reaches under the notch.
        let top = min(visible.maxY, frame.maxY - notchHeight)
        self.visible = CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: max(0, top - visible.minY))
        topCenterX = notch.map { ($0.lowerBound + $0.upperBound) / 2 } ?? frame.midX
    }

    @MainActor
    init(_ screen: NSScreen) {
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let uuid = number.flatMap { CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }
        let id = uuid.map { CFUUIDCreateString(nil, $0) as String } ?? number.map(String.init) ?? screen.localizedName
        var notch: ClosedRange<CGFloat>?
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea, left.maxX <= right.minX {
            notch = left.maxX...right.minX
        }
        self.init(id: id, frame: screen.frame, visible: screen.visibleFrame, notch: notch, notchHeight: screen.safeAreaInsets.top)
    }

    @MainActor static func connected() -> [OrbScreen] { NSScreen.screens.map(OrbScreen.init) }
}

/// The room the orb takes: its size, and how far it reaches to the sides when it is at its widest.
struct OrbBody: Equatable {
    var size: CGFloat
    /// From the middle. Stop and the opener stand outside it, so they never move when the orb changes.
    var reach: CGFloat

    init(size: CGFloat, orb: AppearanceStyle.Orb = .buddy) {
        self.size = size
        switch orb {
        case .clasp: reach = size * 0.77 // Open, with its sign inside.
        case .drop: reach = size * 0.72 // The droplet's orbit.
        case .frame: reach = size * 0.6 // The corners.
        case .wave, .buddy: reach = size / 2
        }
    }

    init(_ style: AppearanceStyle) { self.init(size: CGFloat(style.orbSize), orb: style.orb) }

    /// From the orb's middle to the far edge of a button beside it.
    var side: CGFloat { reach + OrbPlacement.stopGap + OrbPlacement.stopDiameter }

    func frame(at center: CGPoint) -> CGRect { CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size) }
}

/// Where the orb stands and what stands around it. All points are Cocoa screen coordinates.
enum OrbPlacement {
    /// Between the orb and the edge of the visible frame, also under the notch.
    static let edge: CGFloat = 8
    static let stopDiameter: CGFloat = 26
    static let stopGap: CGFloat = 9
    static let openerDiameter: CGFloat = 24
    /// A drop this close to home goes home.
    static let homePull: CGFloat = 44
    static let bubbleGap: CGFloat = 10
    /// The least room under the bubble's top edge; with less the bubble stands beside the orb instead.
    static let bubbleReserve: CGFloat = 190

    /// Every place the orb's center may be: the orb with its buttons always stays inside the visible frame.
    static func travel(_ body: OrbBody, on screen: OrbScreen) -> CGRect {
        let area = screen.visible
        return CGRect(x: area.minX + edge + body.side, y: area.minY + edge + body.size / 2,
                      width: max(0, area.width - 2 * edge - 2 * body.side), height: max(0, area.height - 2 * edge - body.size))
    }

    static func clamp(_ center: CGPoint, _ body: OrbBody, on screen: OrbScreen) -> CGPoint {
        let area = travel(body, on: screen)
        return CGPoint(x: min(max(center.x, area.minX), area.maxX), y: min(max(center.y, area.minY), area.maxY))
    }

    /// Right under the notch, or at the top center.
    static func home(_ body: OrbBody, on screen: OrbScreen) -> CGPoint {
        clamp(CGPoint(x: screen.topCenterX, y: .greatestFiniteMagnitude), body, on: screen)
    }

    static func screen(at point: CGPoint, in screens: [OrbScreen]) -> OrbScreen? {
        func distance(_ frame: CGRect) -> CGFloat {
            hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
        }
        return screens.min { distance($0.frame) < distance($1.frame) }
    }

    // MARK: The label

    /// How far the label's middle moves from under the orb to stay on the screen, and whether it goes above.
    static func label(orb: CGRect, width: CGFloat, height: CGFloat, visible: CGRect) -> (shift: CGFloat, above: Bool) {
        let half = width / 2
        let x = min(max(orb.midX, visible.minX + edge + half), max(visible.maxX - edge - half, visible.minX + edge + half))
        return (x - orb.midX, orb.minY - OrbStage.labelGap - height < visible.minY)
    }

    // MARK: The bubble

    enum BubbleSide: Equatable { case below, right, left }

    struct Bubble: Equatable {
        /// The card's top left corner. It never moves while the answer is written.
        var topLeft: CGPoint
        var side: BubbleSide
        var maxHeight: CGFloat
    }

    /// Under the orb, where the answer can grow down. Near the bottom of the screen: beside the orb, high enough to grow.
    /// The model card stands the same way, with its own height as `reserve`. Neither ever covers `access`, the row under the orb.
    static func bubble(at center: CGPoint, body: OrbBody, width: CGFloat, reserve: CGFloat = bubbleReserve, visible: CGRect, access: CGRect? = nil) -> Bubble {
        let orb = body.frame(at: center)
        func height(from top: CGFloat) -> CGFloat { max(0, top - visible.minY - edge) }
        let below = min(orb.minY, access?.minY ?? orb.minY) - bubbleGap
        if height(from: below) >= reserve {
            let x = min(max(orb.midX - width / 2, visible.minX + edge), max(visible.maxX - edge - width, visible.minX + edge))
            return Bubble(topLeft: CGPoint(x: x.rounded(), y: below.rounded()), side: .below, maxHeight: height(from: below))
        }
        let top = min(max(orb.maxY, visible.minY + edge + reserve), visible.maxY - edge).rounded()
        let left = min(center.x - body.side, access?.minX ?? .infinity) - bubbleGap
        let right = max(center.x + body.side, access?.maxX ?? -.infinity) + bubbleGap
        let fitsRight = right + width <= visible.maxX - edge
        let x = fitsRight ? right : max(visible.minX + edge, left - width)
        return Bubble(topLeft: CGPoint(x: x.rounded(), y: top), side: fitsRight ? .right : .left, maxHeight: height(from: top))
    }

    // MARK: The command bar

    /// The area the bar may use: it hangs under an orb that stands where the bar opens, instead of covering it.
    static func barArea(_ visible: CGRect, orb: CGRect?, anchor: CommandBarAnchor) -> CGRect {
        guard let orb else { return visible }
        let opening = anchor.frame(size: CGSize(width: CommandBarSurface.expandedWidth, height: 52), in: visible)
        guard opening.intersects(orb) else { return visible }
        return CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: max(0, orb.minY - visible.minY))
    }
}

/// Where the user put the orb on each display, as a part of the room it has there. A display without a place has the
/// orb at home.
struct OrbPlaces: Codable, Equatable {
    static let defaultsKey = "orbPlaces"

    struct Place: Codable, Equatable { var x, y: Double }

    /// The display the orb was last put on. It waits there when that monitor is unplugged.
    var last: String?
    var places: [String: Place] = [:]

    func screen(in screens: [OrbScreen]) -> OrbScreen? { screens.first { $0.id == last } ?? screens.first }

    func center(on screen: OrbScreen, _ body: OrbBody) -> CGPoint {
        guard let place = places[screen.id] else { return OrbPlacement.home(body, on: screen) }
        let area = OrbPlacement.travel(body, on: screen)
        return OrbPlacement.clamp(CGPoint(x: area.minX + place.x * area.width, y: area.minY + place.y * area.height),
                                  body, on: screen)
    }

    /// Remembers a drop and says where it ends: at the point, or at home when it is near.
    mutating func put(_ center: CGPoint, on screen: OrbScreen, _ body: OrbBody) -> CGPoint {
        last = screen.id
        let home = OrbPlacement.home(body, on: screen)
        let inside = OrbPlacement.clamp(center, body, on: screen)
        guard hypot(inside.x - home.x, inside.y - home.y) >= OrbPlacement.homePull else {
            places[screen.id] = nil
            return home
        }
        let area = OrbPlacement.travel(body, on: screen)
        places[screen.id] = Place(x: area.width > 0 ? (inside.x - area.minX) / area.width : 0.5,
                                  y: area.height > 0 ? (inside.y - area.minY) / area.height : 0.5)
        return inside
    }

    static func load(from defaults: UserDefaults?) -> OrbPlaces {
        defaults?.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(OrbPlaces.self, from: $0) } ?? OrbPlaces()
    }

    func save(to defaults: UserDefaults?) { defaults?.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey) }
}

/// A damped spring for one coordinate. A new target keeps the speed, so a move can be caught halfway.
struct OrbSpring: Equatable {
    var value: Double
    var velocity: Double = 0
    var target: Double

    private static let response = 0.36, damping = 0.76

    var isSettled: Bool { abs(value - target) < 0.3 && abs(velocity) < 6 }

    mutating func step(_ time: Double) {
        let omega = 2 * Double.pi / Self.response
        var left = min(max(time, 0), 0.1)
        while left > 0 {
            let dt = min(left, 1.0 / 240)
            velocity += (omega * omega * (target - value) - 2 * Self.damping * omega * velocity) * dt
            value += velocity * dt
            left -= dt
        }
    }
}
