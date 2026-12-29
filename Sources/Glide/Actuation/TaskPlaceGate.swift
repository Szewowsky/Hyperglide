import AppKit
import GlideCore
import Security

/// AX says what the object is. The window server independently says who is on top at that point.
enum TaskSurface: Equatable, Sendable {
    case window, panel(pid_t), menu, menuBar

    var isPanel: Bool {
        if case .panel = self { return true }
        return false
    }

    func matches(_ window: ScreenWindow, app: pid_t) -> Bool {
        // A dragged image can belong to the app while hiding somebody else's drop target.
        guard window.layer != Int(CGWindowLevelForKey(.draggingWindow)),
              window.layer != Int(CGWindowLevelForKey(.dockWindow)) else { return false }
        switch self {
        case .menuBar: return window.layer == Int(CGWindowLevelForKey(.mainMenuWindow))
        case .panel(let service): return window.pid == app || window.pid == service
        case .window, .menu: return window.pid == app
        }
    }
}

@MainActor
struct TaskPlaceGate {
    let place: TaskPlace
    let resolver: any ElementResolving
    let cursor: () -> CGPoint
    var windows: () -> [ScreenWindow] = ScreenWindow.all
    var screens: () -> [CGRect] = { NSScreen.screens.map(ScreenGeometry.quartzFrame(of:)) }
    var read: (pid_t, TaskAX.Probe) async -> TaskSurface? = TaskAX.read
    var recipient: (CGPoint) -> Int = {
        NSWindow.windowNumber(at: ScreenGeometry.cocoaPoint(fromQuartz: $0), belowWindowWithWindowNumber: 0)
    }

    // The executor creates a fresh gate at each check, but the click must keep its original windows.
    final class ClickWindow {
        var normal: (point: CGPoint, target: ScreenWindow)?
        var throughDock: (point: CGPoint, dock: ScreenWindow, target: ScreenWindow, valid: () -> Bool)?
    }
    var clickWindow = ClickWindow()
    var verifyOwners: (pid_t, InstalledApps.Copy, String) async -> (() -> Bool)? = { dockPID, copy, id in
        guard let dock = NSRunningApplication(processIdentifier: dockPID), dock.bundleIdentifier == "com.apple.dock",
              dock.bundleURL?.path == "/System/Library/CoreServices/Dock.app",
              let bundle = copy.bundle, let target = NSRunningApplication(processIdentifier: copy.process),
              target.bundleIdentifier == id, target.bundleURL == bundle,
              !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        let signed = await Task.detached(priority: .userInitiated) {
            func matches(_ pid: pid_t, _ rule: String) -> Bool {
                var code: SecCode?, requirement: SecRequirement?
                let attributes = [kSecGuestAttributePid: pid] as CFDictionary
                guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
                      SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
                return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
            }
            return matches(dockPID, "anchor apple and identifier \"com.apple.dock\"")
                && matches(copy.process, "anchor apple generic and identifier \"\(id)\"")
        }.value
        guard signed else { return nil }
        return { !dock.isTerminated && !target.isTerminated }
    }

    static func onScreen(_ point: CGPoint, _ screens: [CGRect]) -> Bool {
        screens.contains { frame in
            frame.insetBy(dx: 5, dy: 0).contains(point) || frame.insetBy(dx: 0, dy: 5).contains(point)
        }
    }

    static func allowedInMenu(_ request: TaskGateRequest) -> Bool {
        switch request.action {
        case .click: return true
        case .key(let keys):
            return keys.count == 1 && keys[0].key == "escape" && keys[0].modifiers.isEmpty
        default: return false
        }
    }

    private var menuLevel: Int { Int(CGWindowLevelForKey(.popUpMenuWindow)) }

    private func visible(_ list: [ScreenWindow]) -> [ScreenWindow] {
        let own = ProcessInfo.processInfo.processIdentifier
        return list.filter { $0.pid != own && $0.alpha > 0 }
    }

    private func dockTarget(_ point: CGPoint, _ list: [ScreenWindow], _ all: [ScreenWindow]) -> ScreenWindow? {
        let pair = list.lazy.filter { $0.frame.contains(point) }.prefix(2)
        guard let dock = pair.first, dock.layer == Int(CGWindowLevelForKey(.dockWindow)),
              dock.pid > 0, dock.pid != place.pid, dock.number > 0,
              screens().filter({ $0.contains(point) }) == [dock.frame],
              let target = pair.dropFirst().first, target.pid == place.pid, target.layer == 0,
              target.number > 0, target.number != dock.number,
              all.filter({ $0.number == target.number || $0.number == dock.number }).count == 2,
              !list.contains(where: { $0.layer == menuLevel }),
              recipient(point) == target.number else { return nil }
        return target
    }

    /// The last AX reads for AC can outlive the place check. Reuse its original window without waiting again.
    func stillReceivesAllClear(at point: CGPoint) -> Bool {
        let all = windows(), list = visible(all)
        guard Self.onScreen(point, screens()), let first = list.first(where: { $0.frame.contains(point) }) else { return false }
        if let pin = clickWindow.throughDock {
            return pin.point == point && pin.dock == first && pin.valid() && dockTarget(point, list, all) == pin.target
        }
        guard let pin = clickWindow.normal, pin.point == point, first == pin.target,
              first.pid == place.pid, first.layer == 0, first.number > 0,
              all.filter({ $0.number == first.number }).count == 1, !list.contains(where: { $0.layer == menuLevel }) else { return false }
        return recipient(point) == first.number
    }

    func refusal(of request: TaskGateRequest, revision: Int, retryMenuChange: Bool = true) async -> TaskGateRefusal? {
        func live() -> Bool { !Task.isCancelled && place.inFront && place.revision == revision }
        guard request.app == place.app, live() else { return .outsideApp }
        let pid = place.pid
        let before = windows()
        let initial = visible(before)
        guard !initial.isEmpty else { return .outsideApp }
        let menus = initial.filter { $0.layer == menuLevel }
        let acceptsMenu = Self.allowedInMenu(request)
        if !acceptsMenu {
            for window in menus {
                let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
                guard initial.first(where: { $0.frame.contains(center) }) == window, live(),
                      let surface = await read(pid, .point(center)), surface.matches(window, app: pid),
                      surface == .window || surface.isPanel else { return .outsideApp }
            }
        }

        var hits: [(CGPoint, ScreenWindow)] = []
        func mouse(_ point: CGPoint, element: ResolvedElement? = nil) async -> Bool {
            guard live(), Self.onScreen(point, screens()),
                  let first = initial.first(where: { $0.frame.contains(point) }) else { return false }
            if first.layer == Int(CGWindowLevelForKey(.dockWindow)) {
                guard case .click(_, .left, 1, []) = request.action, clickWindow.normal == nil,
                      let target = dockTarget(point, initial, before) else { return false }
                switch request.moment {
                case .start, .move, .click: break
                default: return false
                }
                if let pin = clickWindow.throughDock {
                    guard pin.point == point, pin.dock == first, pin.target == target, pin.valid() else { return false }
                } else {
                    guard case .start = request.moment,
                          let valid = await verifyOwners(first.pid, place.copy, place.app.bundleID), live(), valid() else { return false }
                    clickWindow.throughDock = (point, first, target, valid)
                }
                if let element {
                    guard element.pid == pid, let ax = element.axElement,
                          await read(pid, .element(ax)) == .window, live() else { return false }
                }
                return await read(pid, .point(point)) == .window
            }
            guard clickWindow.throughDock == nil else { return false }
            if case .click = request.action, clickWindow.normal == nil { clickWindow.normal = (point, first) }
            if let element {
                guard let ax = element.axElement, let surface = await read(pid, .element(ax)),
                      element.pid == pid || surface == .panel(element.pid), live() else { return false }
            }
            guard let surface = await read(pid, .point(point)), surface.matches(first, app: pid),
                  surface != .menu || acceptsMenu else { return false }
            hits.append((point, first))
            return true
        }
        func target(_ target: Target) async -> Bool {
            switch target {
            case .point(let point): return await mouse(resolver.currentCanvas.toScreen(point))
            case .element(let id):
                guard let resolved = resolver.resolve(elementID: id) else { return false }
                let frame = resolved.info.frame
                return await mouse(CGPoint(x: frame.midX, y: frame.midY), element: resolved)
            }
        }
        func keyboard() async -> Bool {
            guard live(), let surface = await read(pid, .focus) else { return false }
            return surface != .menu && surface != .menuBar || acceptsMenu
        }

        let allowed: Bool
        switch request.moment {
        case .start:
            switch request.action {
            case .click(let t, _, _, _), .move(let t): allowed = await target(t)
            case .set(let t, _):
                guard await target(t) else { return .outsideApp }
                allowed = await keyboard()
            case .scroll(let t?, _, _): allowed = await target(t)
            case .scroll(nil, _, _): allowed = await mouse(cursor())
            case .drag(let from, let to):
                guard await target(from) else { return .outsideApp }
                allowed = await target(to)
            case .key, .type: allowed = await keyboard()
            case .open: allowed = true
            default: allowed = false
            }
        case .move(let p), .click(let p), .dragStart(let p), .drop(let p): allowed = await mouse(p)
        case .scroll(let p): allowed = await mouse(p ?? cursor())
        case .keys, .text: allowed = await keyboard()
        case .press(let element), .focus(let element):
            guard live(), await read(pid, .element(element)) != nil else { return .outsideApp }
            switch request.action {
            case .click(let t, _, _, _): allowed = await target(t)
            case .set(let t, _):
                guard await target(t) else { return .outsideApp }
                allowed = await keyboard()
            default: allowed = false
            }
        case .open: allowed = true
        }
        guard allowed else { return .outsideApp }
        let after = windows()
        let final = visible(after)
        if let pin = clickWindow.throughDock {
            guard live(), pin.valid(), final.first(where: { $0.frame.contains(pin.point) }) == pin.dock,
                  dockTarget(pin.point, final, after) == pin.target else { return .outsideApp }
        }
        guard !final.isEmpty, hits.allSatisfy({ point, first in final.first(where: { $0.frame.contains(point) }) == first }),
              live() else { return .outsideApp }
        // Suggestions can appear or resize during a focus read. Recheck the new stack once.
        if !acceptsMenu, final.filter({ $0.layer == menuLevel }) != menus {
            guard retryMenuChange else { return .outsideApp }
            return await refusal(of: request, revision: revision, retryMenuChange: false)
        }
        return nil
    }
}
