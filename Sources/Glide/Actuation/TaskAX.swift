import AppKit

/// Ownership probes never ask a covering app for its name, title or text.
struct TaskAX {
    enum Probe: @unchecked Sendable {
        case focus, point(CGPoint), element(AXUIElement)
    }

    static let panelService = "com.apple.appkit.xpc.openAndSavePanelService"
    let pid: pid_t
    let app: AXUIElement
    private(set) var reader: ActuationAX.FieldReader
    var owner: (AXUIElement) -> pid_t? = ActuationAX.pid(of:)
    private var attachmentBudget: Duration = .milliseconds(200)
    private var attachmentTimedOut: (() -> Void)?

    init(_ pid: pid_t, reader: ActuationAX.FieldReader = .live(timeout: 0.1)) {
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        self.reader = reader
    }

    static func read(_ pid: pid_t, _ probe: Probe) async -> TaskSurface? {
        await Task.detached(priority: .userInitiated) { TaskAX(pid).surface(probe) }.value
    }

    private func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
        let result = reader.value(element, name)
        return result.status == .success ? result.value : nil
    }

    private func link(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        ActuationAX.axElement(value(element, name))
    }

    private func list(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
        PerceptionAX.elements(value(element, name))
    }

    typealias SystemValue = (AXUIElement, String) -> (status: AXError, value: AnyObject?)

    /// Keep the verified handle. A second system-wide lookup could already be looking at a different app.
    private func focus(checkingPassword: Bool = false, systemValue: SystemValue) -> (element: AXUIElement, surface: TaskSurface)? {
        let system = AXUIElementCreateSystemWide()
        func systemLink(_ name: String) -> AXUIElement? {
            let result = systemValue(system, name)
            return result.status == .success ? ActuationAX.axElement(result.value) : nil
        }
        guard let focused = systemLink(kAXFocusedApplicationAttribute), let keyboard = owner(focused),
              keyboard == pid || reader.bundleID(focused) == Self.panelService,
              // Only the focused app handle can carry the longer password timeout without changing the global limit.
              let field = checkingPassword ? link(focused, kAXFocusedUIElementAttribute) : systemLink(kAXFocusedUIElementAttribute),
              let local = link(app, kAXFocusedUIElementAttribute), CFEqual(local, field),
              let surface = surface(of: field), keyboard == pid || surface == .panel(keyboard) else { return nil }
        if checkingPassword {
            guard let current = systemLink(kAXFocusedApplicationAttribute), owner(current) == keyboard,
                  CFEqual(current, focused) else { return nil }
        }
        return (field, surface)
    }

    struct FocusTimeout: Error {}

    /// Only a timeout merits a longer wait. A different owner or missing evidence ends this read.
    func fieldForDescription(timeout: Float, systemValue: SystemValue) throws -> AXUIElement? {
        var probe = self
        var timedOut = false
        let checkingPassword = timeout >= ActuationAX.queryTimeout
        if checkingPassword {
            probe.attachmentTimedOut = { timedOut = true }
            // Two nested sheets take five queries after the first role check.
            if timeout == ActuationAX.retryTimeout { probe.attachmentBudget = .seconds(5) }
        }
        probe.reader.value = { element, name in
            let answer = reader.value(element, name)
            if answer.status == .cannotComplete { timedOut = true }
            return answer
        }
        probe.reader.values = { element, names in
            let answer = reader.values(element, names)
            if answer.status == .cannotComplete || answer.values.contains(where: { ActuationAX.axError($0) == .cannotComplete }) {
                timedOut = true
            }
            return answer
        }
        let focused = probe.focus(checkingPassword: checkingPassword) { system, name in
            let answer = systemValue(system, name)
            if answer.status == .cannotComplete { timedOut = true }
            return answer
        }
        if timedOut { throw FocusTimeout() }
        return focused?.element
    }

    static func focusedField(_ pid: pid_t, timeout: Float) async throws -> ActuationAX.FocusedField? {
        try await Task.detached(priority: .userInitiated) { () throws -> ActuationAX.FocusedField? in
            let probe = TaskAX(pid, reader: .live(timeout: timeout))
            guard let element = try probe.fieldForDescription(timeout: timeout, systemValue: readSystem) else { return nil }
            return await ActuationAX.describeField(element)
        }.value
    }

    // Setting a timeout on the system-wide element changes it for the entire process.
    private static func readSystem(_ system: AXUIElement, _ name: String) -> (status: AXError, value: AnyObject?) {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(system, name as CFString, &value)
        return (status, value)
    }

    private static func hit(_ root: AXUIElement, _ point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &element) == .success else { return nil }
        return element
    }

    func surface(_ probe: Probe, systemValue: SystemValue = TaskAX.readSystem,
                 setTimeout: (AXUIElement, Float) -> AXError = AXUIElementSetMessagingTimeout,
                 hit: (AXUIElement, CGPoint) -> AXUIElement? = TaskAX.hit) -> TaskSurface? {
        switch probe {
        case .element(let element): return surface(of: element)
        case .focus: return focus(systemValue: systemValue)?.surface
        case .point(let p):
            guard let first = hit(AXUIElementCreateSystemWide(), p) else { return nil }
            guard owner(first) == ProcessInfo.processInfo.processIdentifier else { return surface(of: first, point: p) }
            _ = setTimeout(app, 0.1)
            guard let behind = hit(app, p) else { return nil }
            return surface(of: behind, point: p)
        }
    }

    /// The app's actual AX windows, including an attached sheet. A panel process alone proves nothing.
    func surface(of element: AXUIElement, point: CGPoint? = nil) -> TaskSurface? {
        guard let process = owner(element), process > 0,
              process == pid || reader.bundleID(element) == Self.panelService else { return nil }
        let fields = reader.values(element, [kAXRoleAttribute, kAXWindowAttribute, kAXTopLevelUIElementAttribute])
        guard fields.status == .success, fields.values.count == 3, let role = fields.values[0] as? String else { return nil }
        if ["AXMenuBarItem", "AXMenuItem", "AXMenu", "AXMenuBar"].contains(role) {
            guard process == pid else { return nil }
            return menu(element, role: role, point: point)
        }
        let window = role == "AXWindow" ? element : ActuationAX.axElement(fields.values[1])
        guard let window, list(app, kAXWindowsAttribute).contains(where: { CFEqual($0, window) }),
              let windowPID = owner(window), windowPID == pid || windowPID == process else { return nil }
        let top = role == "AXSheet" || role == "AXPopover" ? element : ActuationAX.axElement(fields.values[2])
        // A root window need not have an ancestor. Its own PID and AXWindows entry were checked above.
        guard let top else {
            guard role == "AXWindow", process == pid else { return nil }
            let error = ActuationAX.axError(fields.values[2])
            return fields.values[2] is NSNull || error == .noValue || error == .attributeUnsupported ? .window : nil
        }
        if !CFEqual(top, window) {
            guard attached(top, to: window, process: process) else { return nil }
        } else if process != pid {
            guard ["AXDialog", "AXSystemDialog"].contains(value(window, kAXSubroleAttribute) as? String ?? "") else { return nil }
        }
        return process == pid ? .window : .panel(process)
    }

    private func attached(_ top: AXUIElement, to window: AXUIElement, process: pid_t) -> Bool {
        guard let topPID = owner(top), topPID == pid || topPID == process,
              let role = value(top, kAXRoleAttribute) as? String else { return false }
        let popover = role == "AXPopover" && process == pid
        guard popover || role == "AXSheet" else { return false }
        var child = top
        let deadline = ContinuousClock.now + attachmentBudget
        for _ in 0..<24 {
            guard ContinuousClock.now < deadline else { attachmentTimedOut?(); return false }
            let answer = reader.value(child, kAXParentAttribute)
            let parent: AXUIElement
            if answer.status == .success, let link = ActuationAX.axElement(answer.value) {
                parent = link
            } else if !popover, answer.status == .noValue {
                // A direct sheet can be listed by the window without exposing its own parent.
                parent = window
            } else { return false }
            guard let parentPID = owner(parent), parentPID == pid || parentPID == process,
                  !CFEqual(child, parent) else { return false }
            if !popover {
                let sheets = reader.value(parent, "AXSheets")
                let attached = sheets.status == .attributeUnsupported ? list(parent, kAXChildrenAttribute)
                    : (sheets.status == .success ? PerceptionAX.elements(sheets.value) : [])
                guard attached.contains(where: { CFEqual($0, child) }) else { return false }
            }
            if CFEqual(parent, window) { return true }
            guard let kind = value(parent, kAXRoleAttribute) as? String,
                  popover ? kind != "AXWindow" && kind != "AXApplication" : kind == "AXSheet" else { return false }
            child = parent
        }
        return false
    }

    /// Follow the item's own parents to the task's menu bar, excluding the entire first (Apple) branch.
    /// A context menu instead ends in the app or a window of that app.
    private func menu(_ element: AXUIElement, role: String, point: CGPoint?) -> TaskSurface? {
        guard role != "AXMenuBar" else { return nil }
        if let point {
            let frame = reader.values(element, [kAXPositionAttribute, kAXSizeAttribute])
            guard frame.status == .success, frame.values.count == 2,
                  let origin = PerceptionAX.point(frame.values[0]), let size = PerceptionAX.size(frame.values[1]),
                  CGRect(origin: origin, size: size).contains(point) else { return nil }
        }
        var item = element
        let deadline = ContinuousClock.now + .milliseconds(200)
        for _ in 0..<24 {
            guard ContinuousClock.now < deadline, let parent = link(item, kAXParentAttribute), owner(parent) == pid else { return nil }
            if CFEqual(parent, app) { return role == "AXMenuBarItem" ? nil : .menu }
            guard let kind = value(parent, kAXRoleAttribute) as? String else { return nil }
            if kind == "AXMenuBar" {
                guard let bar = link(app, kAXMenuBarAttribute), CFEqual(bar, parent),
                      list(bar, kAXChildrenAttribute).dropFirst().contains(where: { CFEqual($0, item) }) else { return nil }
                return role == "AXMenuBarItem" ? .menuBar : .menu
            }
            if kind == "AXWindow" {
                guard role != "AXMenuBarItem", list(app, kAXWindowsAttribute).contains(where: { CFEqual($0, parent) }) else { return nil }
                return .menu
            }
            item = parent
        }
        return nil
    }
}
