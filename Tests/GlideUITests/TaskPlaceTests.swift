import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

@MainActor
final class TaskPlaceTests: XCTestCase {
    let app = TaskApp(bundleID: "com.example.notes", name: "Notes")
    let canvas = PictureWithoutSwitchTests.canvas
    let pid: pid_t = 42

    func testOnlySelectedCopyAndFullMonitorEvenWithWarmForeignFrame() async throws {
        let settings = AppSettings(defaults: InMemoryDefaults(), preferredLanguages: ["pl"])
        let rules = ScreenshotRules(settings: settings, running: { XCTFail("No ordinary scope"); return [] })
        let backend = PictureTestBackend()
        let capture = PerceptionScreenCapture(backend: backend, rules: rules)
        capture.updateStreaming(phase: .thinking, policy: .always)
        _ = await capture.jpeg(displayID: 8, canvas: canvas, notBefore: 0)
        await capture.waitForLifecycle()
        capture.recordTestFrame(PictureTestBackend.frame(4, 4))
        let scope = PictureScope.only([.init(processID: pid, bundleID: app.bundleID)])
        let picture = rules.picture(app: app, pid: pid, inFront: true, enabled: true)
        XCTAssertEqual(picture, .visible(pid: pid, scope: scope, version: rules.taskVersion))
        var listed = [(pid, app.bundleID), (pid + 1, app.bundleID), (pid, "FOREIGN"), (12, "PRIVATE")]
        backend.answer = { key in
            XCTAssertEqual(key.scope, scope)
            XCTAssertEqual(key.area, self.canvas.displayFrame.size)
            return key.scope.picked(from: listed, processID: { $0.0 }, bundleID: { $0.1 }).map { Data($0.map { $0.1 }.joined().utf8) }
        }
        func shot() async -> Data? {
            await capture.jpeg(displayID: 8, canvas: canvas, notBefore: 0, taskPicture: picture)
        }
        let first = await shot()
        XCTAssertEqual(first, Data(app.bundleID.utf8))
        listed.removeFirst()
        let missing = await shot()
        XCTAssertNil(missing)
        listed = []
        let empty = await shot()
        XCTAssertNil(empty)
        backend.answer = { _ in
            settings.appsWithoutScreenshots.set(true, self.app.bundleID, name: "Notes")
            settings.appsWithoutScreenshots.set(false, self.app.bundleID, name: "Notes")
            return Data([0xFF])
        }
        let stale = await shot()
        XCTAssertNil(stale)
        let count = backend.keys.count
        let again = await shot()
        XCTAssertNil(again)
        XCTAssertEqual(count, backend.keys.count)
        capture.stop()
        await capture.waitForLifecycle()
    }

    func testTaskPictureNotesAndInvalidation() {
        let settings = AppSettings(defaults: InMemoryDefaults(), preferredLanguages: ["pl"])
        let rules = ScreenshotRules(settings: settings, running: { [] })
        func view(_ front: Bool = true, _ enabled: Bool = true) -> TaskPicture {
            rules.picture(app: app, pid: pid, inFront: front, enabled: enabled)
        }
        XCTAssertEqual(view(false), .notInFront)
        XCTAssertEqual(view(true, false), .off)
        for bad in [Int32(-1), 0] {
            XCTAssertEqual(rules.picture(app: app, pid: bad, inFront: true, enabled: true), .off)
        }
        let old = view()
        rules.invalidateTaskPicture()
        XCTAssertNotEqual(old, view())
        settings.appsWithoutScreenshots.set(true, "foreign", name: "Other")
        XCTAssertEqual(view(), .visible(pid: pid, scope: .only([.init(processID: pid, bundleID: app.bundleID)]), version: rules.taskVersion))
        settings.appsWithoutScreenshots.set(true, app.bundleID, name: app.name)
        XCTAssertEqual(view(), .protectedApp)
        settings.appsWithoutScreenshots = AppsWithoutScreenshots(saved: 42)
        XCTAssertEqual(view(), .protectedApp)
    }
}

extension TaskPlaceTests {
    func testEveryCornerSecondScreenAndForeignLayers() {
        let screens = [CGRect(x: 0, y: 0, width: 900, height: 600), CGRect(x: -800, y: -300, width: 800, height: 600)]
        for screen in screens {
            for x in [screen.minX + 4, screen.maxX - 1, screen.maxX - 5] {
                for y in [screen.minY, screen.maxY - 4, screen.maxY - 5] {
                    XCTAssertFalse(TaskPlaceGate.onScreen(CGPoint(x: x, y: y), screens))
                }
            }
            XCTAssertTrue(TaskPlaceGate.onScreen(CGPoint(x: screen.minX + 5, y: screen.minY + 1), screens))
        }
        XCTAssertFalse(TaskPlaceGate.onScreen(CGPoint(x: -10, y: 400), screens))
        let cover = ScreenWindow(pid: 70, layer: 0, frame: screens[1])
        let own = ScreenWindow(pid: pid, layer: 0, frame: screens[1])
        let bar = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.mainMenuWindow)), frame: screens[1])
        let dock = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.dockWindow)), frame: screens[1])
        XCTAssertTrue(TaskSurface.window.matches(own, app: pid))
        for window in [cover, bar, dock] {
            XCTAssertFalse(TaskSurface.window.matches(window, app: pid))
        }
        XCTAssertTrue(TaskSurface.menuBar.matches(bar, app: pid))
        XCTAssertFalse(TaskSurface.menuBar.matches(dock, app: pid))
        XCTAssertFalse(TaskSurface.menuBar.matches(cover, app: pid))
        XCTAssertFalse(TaskSurface.panel(71).matches(cover, app: pid))
        XCTAssertTrue(TaskSurface.panel(70).matches(cover, app: pid))
        XCTAssertTrue(TaskSurface.panel(70).matches(own, app: pid))
    }

    func testMenuOnlyAllowsClickAndPlainEscape() {
        func allowed(_ action: Action, _ moment: TaskGateRequest.Moment = .start) -> Bool {
            TaskPlaceGate.allowedInMenu(.init(app: app, action: action, moment: moment))
        }
        let click = Action.click(.element(1), button: .left, count: 1, modifiers: [])
        XCTAssertTrue(allowed(click))
        XCTAssertTrue(allowed(click, .move(.zero)))
        XCTAssertTrue(allowed(.key([.init(key: "escape")])))
        XCTAssertFalse(allowed(.key([.init(modifiers: [.command], key: "escape")])))
        for key in ["down", "return", "tab", "space"] {
            XCTAssertFalse(allowed(.key([.init(key: key)])))
            XCTAssertFalse(allowed(.type("\n\t"), .keys([.init(key: key)])))
        }
        for action: Action in [.type("x"), .move(.element(1)), .open("Notes"), .scroll(nil, dx: 0, dy: 1),
                               .set(.element(1), ""), .drag(from: .element(1), to: .element(2))] {
            XCTAssertFalse(allowed(action))
        }
    }
}

extension TaskPlaceTests {
    private final class Screen: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 900, height: 600), size: CGSize(width: 900, height: 600))
        let lastObservation: ScreenObservation? = nil
        var owner: pid_t = 42
        var buttonFrame = CGRect(x: 80, y: 80, width: 40, height: 40)
        func resolve(elementID: Int) -> ResolvedElement? {
            guard elementID == 1 else { return nil }
            let info = UIElementInfo(id: 1, role: "AXButton", label: "Save", frame: buttonFrame)
            return .init(info: info, axElement: AXUIElementCreateApplication(owner), pid: owner)
        }
    }

    func testTopWindowFocusMenuNumberAndLostFront() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let copy = InstalledApps.Copy(process: pid, bundle: nil)
        var front = pid
        var returns = 0
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in returns += 1 }, front: { front })
        var ends: [AgentTaskReason] = []
        let place = TaskPlace(app: app, copy: copy, host: host, remote: mac.remote, end: { ends.append($0) })
        defer { place.close() }
        let screen = Screen()
        let point = CGPoint(x: 100, y: 100)
        let own = ScreenWindow(pid: pid, layer: 0, frame: screen.currentCanvas.displayFrame)
        var cover = own
        cover.pid = 51
        var stack = [own]
        var focus: TaskSurface? = .window, numbered = true, hit: TaskSurface? = .window
        var onRead: (() -> Void)?
        var probes = 0
        let gate = TaskPlaceGate(place: place, resolver: screen, cursor: { point }, windows: { stack }, screens: { [own.frame] },
                                 read: { _, probe in
            probes += 1
            onRead?()
            switch probe {
            case .focus: return focus
            case .element: return numbered ? .window : nil
            case .point: return hit
            }
        })
        let click = Action.click(.element(1), button: .left, count: 1, modifiers: [])
        let keys = Action.key([KeyCombo(key: "down")])
        func check(_ expected: Bool, _ action: Action, _ moment: TaskGateRequest.Moment = .start, line: UInt = #line) async {
            let answer = await gate.refusal(of: .init(app: app, action: action, moment: moment), revision: 0)
            XCTAssertEqual(answer, expected ? nil : .outsideApp, line: line)
        }
        await check(true, click)
        screen.owner = 51
        await check(false, click)
        screen.owner = pid
        numbered = false
        await check(false, click, .press(AXUIElementCreateApplication(51)))
        numbered = true
        stack = [cover, own]
        await check(false, click)
        await check(false, .scroll(nil, dx: 0, dy: 1))
        cover.pid = ProcessInfo.processInfo.processIdentifier
        stack = [cover, own]
        await check(true, click)
        focus = nil
        await check(false, keys)
        focus = .window
        var popup = own
        popup.layer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        stack = [popup, own]
        await check(true, keys) // suggestions
        hit = .menu
        await check(false, keys)
        await check(true, click)
        await check(true, .key([.init(key: "escape")]))
        hit = nil
        await check(false, click)
        stack = [own]
        hit = .window
        cover.pid = 52
        onRead = { stack = [cover, own] }
        await check(false, click, .click(point))
        stack = [own]
        onRead = { front = 51 }
        await check(false, .type("hello"), .text("hello"))
        XCTAssertEqual(returns, 1)
        front = pid
        onRead = nil
        let before = probes
        await check(false, keys)
        XCTAssertEqual(before, probes)
        XCTAssertTrue(ends.isEmpty)
        front = 51
        await check(false, keys)
        XCTAssertEqual(ends, [.appLeft])
    }

    func testAXSheetAndDialogNeedBothOwners() {
        let window = AXUIElementCreateApplication(91), sheet = AXUIElementCreateApplication(92)
        let field = AXUIElementCreateApplication(93), other = AXUIElementCreateApplication(94)
        var rootWindows = [window], sheets = [sheet], top = sheet
        var service = TaskAX.panelService
        var dialog = false
        var process: pid_t = 72
        let reader = ActuationAX.FieldReader(values: { _, _ in (.success, ["AXTextField" as NSString, window, top]) },
            value: { _, key in
                switch key {
                case kAXWindowsAttribute: return (.success, rootWindows as NSArray)
                case "AXSheets": return (.success, sheets as NSArray)
                case kAXRoleAttribute: return (.success, "AXSheet" as NSString)
                case kAXSubroleAttribute: return (.success, (dialog ? "AXDialog" : "AXStandardWindow") as NSString)
                default: return (.noValue, nil)
                }
            }, bundleID: { _ in service })
        var ax = TaskAX(pid, reader: reader)
        ax.owner = { [pid] in CFEqual($0, field) ? process : pid }
        XCTAssertEqual(ax.surface(of: field), .panel(72))
        service = "com.foreign"
        XCTAssertNil(ax.surface(of: field))
        service = TaskAX.panelService
        sheets = []
        XCTAssertNil(ax.surface(of: field))
        top = window
        XCTAssertNil(ax.surface(of: field))
        dialog = true
        XCTAssertEqual(ax.surface(of: field), .panel(72))
        rootWindows = [other]
        XCTAssertNil(ax.surface(of: field))
        process = pid
        XCTAssertNil(ax.surface(of: field))
        rootWindows = [window]
        XCTAssertEqual(ax.surface(of: field), .window)
    }
}

extension TaskPlaceTests {
    func testMenuBarRequiresOwnBranchAndAXCoordinates() {
        let bar = AXUIElementCreateApplication(81), apple = AXUIElementCreateApplication(82)
        let file = AXUIElementCreateApplication(83), extra = AXUIElementCreateApplication(84)
        let foreign = AXUIElementCreateApplication(85)
        var origin = CGPoint(x: -520, y: -300), size = CGSize(width: 50, height: 24)
        let reader = ActuationAX.FieldReader(values: { _, names in
            if names.first == kAXRoleAttribute { return (.success, ["AXMenuBarItem" as NSString, NSNull(), NSNull()]) }
            return (.success, [AXValueCreate(.cgPoint, &origin)!, AXValueCreate(.cgSize, &size)!])
        }, value: { _, key in
            switch key {
            case kAXMenuBarAttribute, kAXParentAttribute: return (.success, bar)
            case kAXRoleAttribute: return (.success, "AXMenuBar" as NSString)
            case kAXChildrenAttribute: return (.success, [apple, file] as NSArray)
            default: return (.noValue, nil)
            }
        })
        var ax = TaskAX(pid, reader: reader)
        ax.owner = { [pid] in CFEqual($0, foreign) ? 92 : pid }
        let point = CGPoint(x: -500, y: -290)
        XCTAssertEqual(ax.surface(of: file, point: point), .menuBar)
        XCTAssertNil(ax.surface(of: file, point: .zero))
        for bad in [apple, extra, foreign] { XCTAssertNil(ax.surface(of: bad, point: point)) }
    }
}

extension TaskPlaceTests {
    private final class Permissions: PermissionsProviding {
        var recording = true
        func state(_ kind: PermissionKind) -> PermissionState { kind == .screenRecording && recording ? .granted : .denied }
        func request(_ kind: PermissionKind) async -> PermissionState { XCTFail(); return .denied }
        func openSystemSettings(_ kind: PermissionKind) { XCTFail() }
    }

    func testEngineLimitsBothKindsOfLookAndDropsLateFrame() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        mac.settings.screenshotPolicy = .always
        let copy = InstalledApps.Copy(process: pid, bundle: nil)
        var front = pid
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in }, front: { front })
        let place = TaskPlace(app: app, copy: copy, host: host, remote: mac.remote, end: { _ in XCTFail() })
        defer { place.close() }
        let rules = ScreenshotRules(settings: mac.settings, running: { XCTFail(); return [] })
        let backend = PictureTestBackend(), permissions = Permissions()
        let capture = PerceptionScreenCapture(backend: backend, rules: rules)
        let engine = PerceptionEngine(settings: mac.settings, capture: capture, permissions: permissions)
        engine.taskPlace = place
        let expected = PictureScope.only([.init(processID: pid, bundleID: app.bundleID)])
        backend.answer = { key in Data((key.scope == expected ? "OK" : "SECRET").utf8) }
        let first = await engine.observe(includeScreenshot: true)
        let second = await engine.observe(includeScreenshot: true, wholeDisplay: true)
        for screen in [first, second] {
            XCTAssertEqual(screen.pid, pid)
            XCTAssertEqual(screen.runningApps, [app.name])
            XCTAssertEqual(screen.canvas.region, .display)
            XCTAssertEqual(screen.screenshotJPEG, Data("OK".utf8))
            XCTAssertFalse(ObservationFormatter.format(screen).contains("FOREIGN"))
        }
        XCTAssertEqual(first.canvas, second.canvas)
        XCTAssertEqual(backend.keys.map(\.scope), [expected, expected])
        permissions.recording = false
        XCTAssertEqual(engine.taskPicture, .off)
        permissions.recording = true
        let before = engine.taskPicture
        backend.answer = { _ in front = 51; return Data("STALE".utf8) }
        let stale = await engine.observe(includeScreenshot: true)
        XCTAssertNil(stale.screenshotJPEG)
        XCTAssertNil(engine.lastObservation)
        XCTAssertEqual(engine.taskPicture, .notInFront)
        front = pid
        XCTAssertNotEqual(engine.taskPicture, before)
        engine.taskPlace = nil
        XCTAssertEqual(engine.taskPicture, .off)
        await capture.waitForLifecycle()
    }
}

extension TaskPlaceTests {
    func testAttachedPopoverAndNestedSheetsRequireAnUnbrokenPath() {
        let window = AXUIElementCreateApplication(81), sheet = AXUIElementCreateApplication(82)
        let top = AXUIElementCreateApplication(83), field = AXUIElementCreateApplication(84)
        let foreign = AXUIElementCreateApplication(85)
        var kind = "AXPopover", service = false, detached = false, unreadable = false
        var parent = window
        var wrongOwner: AXUIElement?
        var missingTop = false
        let reader = ActuationAX.FieldReader(values: { _, _ in
            let last: AnyObject = missingTop ? NSNull() : top
            return (.success, ["AXButton" as NSString, window, last])
        }, value: { node, key in
            switch key {
            case kAXWindowsAttribute: return (.success, [window] as NSArray)
            case kAXRoleAttribute: return (.success, (CFEqual(node, top) ? kind : "AXSheet") as NSString)
            case kAXParentAttribute:
                if unreadable { return (.cannotComplete, nil) }
                return (.success, CFEqual(node, top) ? parent : window)
            case "AXSheets":
                if CFEqual(node, window) { return (.success, [sheet] as NSArray) }
                return (.success, (detached ? [] : [top]) as NSArray)
            case kAXSubroleAttribute: return (.success, "AXDialog" as NSString)
            default: return (.attributeUnsupported, nil)
            }
        }, bundleID: { _ in TaskAX.panelService })
        var ax = TaskAX(pid, reader: reader)
        ax.owner = { [pid] node in
            if CFEqual(node, foreign) || wrongOwner.map({ CFEqual(node, $0) }) == true { return 800 }
            return service && CFEqual(node, field) ? 72 : pid
        }
        XCTAssertEqual(ax.surface(of: field), .window)
        parent = foreign
        XCTAssertNil(ax.surface(of: field))
        parent = top
        XCTAssertNil(ax.surface(of: field))
        parent = window
        service = true
        XCTAssertNil(ax.surface(of: field))
        kind = "AXSheet"
        parent = sheet
        for isService in [false, true] {
            service = isService
            XCTAssertEqual(ax.surface(of: field), service ? .panel(72) : .window)
            wrongOwner = sheet
            XCTAssertNil(ax.surface(of: field))
            wrongOwner = nil
            detached = true
            XCTAssertNil(ax.surface(of: field))
            detached = false
            unreadable = true
            XCTAssertNil(ax.surface(of: field))
            unreadable = false
            missingTop = true
            XCTAssertNil(ax.surface(of: field))
            missingTop = false
        }
    }

    func testChangingSuggestionsAndAmbiguousOverlays() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let copy = InstalledApps.Copy(process: pid, bundle: nil)
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in XCTFail() }, front: { [pid] in pid })
        let place = TaskPlace(app: app, copy: copy, host: host, remote: mac.remote, end: { _ in XCTFail() })
        defer { place.close() }
        let screen = Screen(), point = CGPoint(x: 120, y: 120)
        let own = ScreenWindow(pid: pid, layer: 0, frame: screen.currentCanvas.displayFrame)
        var popup = ScreenWindow(pid: pid, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)), frame: CGRect(x: 50, y: 70, width: 120, height: 110))
        var stack = [own]
        var hit: TaskSurface? = .window
        var change: (() -> Void)?
        let gate = TaskPlaceGate(place: place, resolver: screen, cursor: { point }, windows: { stack }, screens: { [own.frame] },
                                 read: { _, probe in
            if case .focus = probe { change?(); return .window }
            return hit
        })
        func check(_ allowed: Bool, click: Bool = false, line: UInt = #line) async {
            let request = click ? TaskGateRequest(app: app, action: .click(.point(point), button: .left, count: 1, modifiers: []), moment: .click(point))
                : TaskGateRequest(app: app, action: .type("x"), moment: .text("x"))
            let result = await gate.refusal(of: request, revision: 0)
            XCTAssertEqual(result, allowed ? nil : .outsideApp, line: line)
        }
        change = { stack = [popup, own] }
        await check(true)
        popup.frame.size.height += 40
        await check(true)
        change = nil
        popup.pid = 72
        stack = [popup, own]
        hit = .panel(72)
        await check(true)
        hit = .panel(73)
        await check(false)
        for surface: TaskSurface? in [.menu, nil, .menuBar, .panel(73)] {
            stack = [own]
            popup.pid = pid
            hit = surface
            change = { stack = [popup, own] }
            if surface == .panel(73) { popup.pid = 72 }
            await check(false)
        }
        change = nil
        hit = .window
        for level: CGWindowLevelKey in [.dockWindow, .draggingWindow, .floatingWindow] {
            var overlay = ScreenWindow(pid: 51, layer: Int(CGWindowLevelForKey(level)), frame: own.frame)
            stack = [overlay, own]
            await check(false, click: true)
            if level == .draggingWindow {
                let icon = ScreenWindow(pid: pid, layer: overlay.layer, frame: own.frame)
                stack = [icon, ScreenWindow(pid: 51, layer: 0, frame: own.frame)]
                await check(false, click: true)
            }
            overlay.alpha = 0
            stack = [overlay, own]
            await check(true, click: true)
        }
    }
}

extension TaskPlaceTests {
    func testAXFocusNeedsMatchingSystemAndAppBeforeReadingLabels() throws {
        let window = AXUIElementCreateApplication(81), field = AXUIElementCreateApplication(82)
        let foreign = AXUIElementCreateApplication(83)
        let application = AXUIElementCreateApplication(pid)
        var keyboard = application, systemField = field
        var error: AXError = .success
        var checked = 0
        let reader = ActuationAX.FieldReader(values: { node, _ in
            checked += 1
            XCTAssertTrue(CFEqual(node, field))
            return (error, ["AXTextField" as NSString, window, window])
        }, value: { node, key in
            switch key {
            case kAXFocusedApplicationAttribute: return (.success, keyboard)
            case kAXFocusedUIElementAttribute: return (.success, CFEqual(node, application) ? field : systemField)
            case kAXWindowsAttribute: return (.success, [window] as NSArray)
            default: XCTFail("Unexpected attribute: \(key)"); return (.attributeUnsupported, nil)
            }
        })
        var ax = TaskAX(pid, reader: reader)
        ax.owner = { [pid] in CFEqual($0, foreign) ? 83 : pid }
        XCTAssertEqual(ax.surface(.focus, systemValue: reader.value), .window)
        error = .cannotComplete
        XCTAssertThrowsError(try ax.fieldForDescription(timeout: ActuationAX.queryTimeout, systemValue: reader.value)) { XCTAssertTrue($0 is TaskAX.FocusTimeout) }
        error = .success
        XCTAssertTrue(CFEqual(try XCTUnwrap(ax.fieldForDescription(timeout: ActuationAX.queryTimeout, systemValue: reader.value)), field))
        systemField = foreign
        XCTAssertNil(ax.surface(.focus, systemValue: reader.value))
        XCTAssertNil(try ax.fieldForDescription(timeout: 0.1, systemValue: reader.value))
        systemField = field
        keyboard = foreign
        XCTAssertNil(try ax.fieldForDescription(timeout: ActuationAX.queryTimeout, systemValue: reader.value))
        XCTAssertEqual(checked, 3)
    }
}

extension TaskPlaceTests {
    func testOwnWindowNeedsNoTopLevelAncestorForHitOrFocus() throws {
        let app = AXUIElementCreateApplication(pid), window = AXUIElementCreateApplication(81)
        var listed = true, role = "AXWindow", owner = pid
        var top: AnyObject = NSNull()
        let reader = ActuationAX.FieldReader(values: { _, _ in
            (.success, [role as NSString, window, top])
        }, value: { _, key in
            switch key {
            case kAXFocusedApplicationAttribute: return (.success, app)
            case kAXFocusedUIElementAttribute: return (.success, window)
            case kAXWindowsAttribute: return (.success, (listed ? [window] : []) as NSArray)
            case kAXSubroleAttribute: return (.success, "AXDialog" as NSString)
            default: return (.noValue, nil)
            }
        }, bundleID: { _ in TaskAX.panelService })
        var ax = TaskAX(pid, reader: reader)
        ax.owner = { [pid] in CFEqual($0, window) ? owner : pid }
        func check(_ expected: TaskSurface?, line: UInt = #line) {
            XCTAssertEqual(ax.surface(of: window, point: CGPoint(x: 135, y: 170)), expected, line: line)
            XCTAssertEqual(ax.surface(.focus, systemValue: reader.value), expected, line: line)
        }
        check(.window)
        var error = AXError.attributeUnsupported
        top = try XCTUnwrap(AXValueCreate(.axError, &error))
        check(.window)
        error = .failure
        top = try XCTUnwrap(AXValueCreate(.axError, &error))
        check(nil)
        XCTAssertNil(try ax.fieldForDescription(timeout: ActuationAX.queryTimeout, systemValue: reader.value))
        error = .cannotComplete
        top = try XCTUnwrap(AXValueCreate(.axError, &error))
        check(nil)
        XCTAssertThrowsError(try ax.fieldForDescription(timeout: ActuationAX.queryTimeout, systemValue: reader.value)) { XCTAssertTrue($0 is TaskAX.FocusTimeout) }
        top = NSNull()
        listed = false
        check(nil)
        listed = true
        owner = 72
        check(nil)
        owner = pid
        role = "AXTextField"
        check(nil)
    }
}

extension TaskPlaceTests {
    func testPasswordBudgetForSlowPopoverAndNestedSheets() async throws {
        for sheets in [false, true] {
            try await Task.detached {
                let app = AXUIElementCreateApplication(42), field = AXUIElementCreateApplication(43)
                let window = AXUIElementCreateApplication(44), parent = AXUIElementCreateApplication(45)
                let top = AXUIElementCreateApplication(46)
                var reads = 0
                var delay = 0.12
                let reader = ActuationAX.FieldReader(values: { _, names in
                    if names.count == 5 {
                        return (.success, ["AXTextField" as NSString, "AXSecureTextField" as NSString, NSNull(), NSNull(), NSNull()])
                    }
                    return (.success, ["AXTextField" as NSString, window, top])
                }, value: { node, key in
                    switch key {
                    case kAXFocusedApplicationAttribute: return (.success, app)
                    case kAXFocusedUIElementAttribute: return (.success, field)
                    case kAXWindowsAttribute: return (.success, [window] as NSArray)
                    default: break
                    }
                    if CFEqual(node, top), key == kAXRoleAttribute {
                        return (.success, (sheets ? "AXSheet" : "AXPopover") as NSString)
                    }
                    reads += 1
                    Thread.sleep(forTimeInterval: delay)
                    switch key {
                    case kAXParentAttribute: return (.success, CFEqual(node, top) ? parent : window)
                    case kAXRoleAttribute: return (.success, (sheets ? "AXSheet" : "AXGroup") as NSString)
                    case "AXSheets": return (.success, (CFEqual(node, window) ? [parent] : [top]) as NSArray)
                    default: return (.attributeUnsupported, nil)
                    }
                })
                var ax = TaskAX(42, reader: reader)
                ax.owner = { _ in 42 }
                let start = ContinuousClock.now
                XCTAssertNil(ax.surface(.focus, systemValue: reader.value))
                XCTAssertLessThan(reads, sheets ? 5 : 3)
                XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(200))
                reads = 0
                XCTAssertThrowsError(try ax.fieldForDescription(timeout: ActuationAX.queryTimeout, systemValue: reader.value)) { XCTAssertTrue($0 is TaskAX.FocusTimeout) }
                reads = 0
                if sheets { delay = 0.32 } // Five queries, each longer than the first AX limit.
                let retry = ContinuousClock.now
                let result = try XCTUnwrap(ax.fieldForDescription(timeout: ActuationAX.retryTimeout, systemValue: reader.value))
                XCTAssertTrue(CFEqual(result, field))
                XCTAssertEqual(reads, sheets ? 5 : 3)
                XCTAssertGreaterThanOrEqual(retry.duration(to: .now), .milliseconds(sheets ? 1600 : 360))
                XCTAssertTrue(ActuationAX.describe(result, using: reader)?.isPassword == true)
            }.value
        }
    }

    func testPlaceFocusAndHitLeaveTheGlobalTimeoutAlone() {
        let app = AXUIElementCreateApplication(pid), window = AXUIElementCreateApplication(81)
        let overlay = AXUIElementCreateApplication(82)
        var focusWrites = 0, hitWrites = 0, appTimeouts = [Float]()
        var available = true
        func system(_ node: AXUIElement, _ name: String) -> (status: AXError, value: AnyObject?) {
            guard available else { return (.cannotComplete, nil) }
            return (.success, name == kAXFocusedApplicationAttribute ? app : window)
        }
        let reader = ActuationAX.FieldReader(values: { _, _ in
            (.success, ["AXWindow" as NSString, window, NSNull()])
        }, value: { node, name in
            if !CFEqual(node, app) {
                focusWrites += 1 // FieldReader.live sets a timeout before every read.
                return system(node, name)
            }
            if name == kAXWindowsAttribute { return (.success, [window] as NSArray) }
            return (.success, window)
        })
        var ax = TaskAX(pid, reader: reader)
        ax.owner = { [pid] in CFEqual($0, overlay) ? ProcessInfo.processInfo.processIdentifier : pid }
        func hit() -> TaskSurface? {
            ax.surface(.point(.zero), systemValue: system, setTimeout: { node, timeout in
                if CFEqual(node, app) { appTimeouts.append(timeout) } else { hitWrites += 1 }
                return .success
            }, hit: { node, _ in
                guard available else { return nil }
                return CFEqual(node, app) ? window : overlay
            })
        }
        XCTAssertEqual(ax.surface(.focus, systemValue: system), .window)
        XCTAssertEqual(hit(), .window)
        available = false
        XCTAssertNil(ax.surface(.focus, systemValue: system))
        XCTAssertNil(hit())
        XCTAssertEqual(appTimeouts, [0.1])
        XCTAssertEqual(focusWrites, 0)
        XCTAssertEqual(hitWrites, 0)
    }

    func testPasswordReadKeepsSystemQueriesOffThePerElementTimeout() throws {
        let app = AXUIElementCreateApplication(pid), field = AXUIElementCreateApplication(43)
        let window = AXUIElementCreateApplication(44)
        var systemReads = 0, globalWrites = 0, localReads = 0
        var failure = false
        func system(_ node: AXUIElement, _ key: String) -> (status: AXError, value: AnyObject?) {
            systemReads += 1
            XCTAssertEqual(key, kAXFocusedApplicationAttribute)
            if failure { return (.cannotComplete, nil) }
            return (.success, app)
        }
        let reader = ActuationAX.FieldReader(values: { _, _ in
            (.success, ["AXTextField" as NSString, window, window])
        }, value: { node, key in
            if !CFEqual(node, app) {
                globalWrites += 1 // The per-element reader sets its timeout on every supplied handle.
                return system(node, key)
            }
            localReads += 1
            if key == kAXWindowsAttribute { return (.success, [window] as NSArray) }
            return (.success, field)
        })
        var ax = TaskAX(pid, reader: reader)
        ax.owner = { [pid] _ in pid }
        XCTAssertNotNil(try ax.fieldForDescription(timeout: ActuationAX.retryTimeout, systemValue: system))
        failure = true
        XCTAssertThrowsError(try ax.fieldForDescription(timeout: ActuationAX.retryTimeout, systemValue: system)) { XCTAssertTrue($0 is TaskAX.FocusTimeout) }
        XCTAssertEqual(systemReads, 3)
        XCTAssertEqual(localReads, 3)
        XCTAssertEqual(globalWrites, 0)
    }
}

extension TaskPlaceTests {
    func testPasswordRetryRejectsKeyboardTakeoverAndDisagreeingFields() throws {
        let focused = AXUIElementCreateApplication(81), field = AXUIElementCreateApplication(82)
        let window = AXUIElementCreateApplication(83), other = AXUIElementCreateApplication(84)
        for takeover in [true, false] {
            var keyboard = focused
            let reader = ActuationAX.FieldReader(values: { _, _ in (.success, ["AXTextField" as NSString, window, window]) },
                value: { node, name in
                    if name == kAXWindowsAttribute { return (.success, [window] as NSArray) }
                    guard name == kAXFocusedUIElementAttribute else { return (.attributeUnsupported, nil) }
                    if CFEqual(node, focused) {
                        if takeover { keyboard = other }
                        return (.success, field)
                    }
                    return (.success, takeover ? field : other)
                })
            var ax = TaskAX(pid, reader: reader)
            ax.owner = { [pid] in CFEqual($0, other) ? 84 : pid }
            let result = try ax.fieldForDescription(timeout: ActuationAX.retryTimeout) { _, name in
                (.success, name == kAXFocusedApplicationAttribute ? keyboard : field)
            }
            XCTAssertNil(result)
        }
    }
}

extension TaskPlaceTests {
    func testClickThroughFullDisplayDockLayerToVerifiedWindow() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let copy = InstalledApps.Copy(process: pid, bundle: URL(fileURLWithPath: "/Applications/Notes.app"))
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in XCTFail() }, front: { [pid] in pid })
        let place = TaskPlace(app: app, copy: copy, host: host, remote: mac.remote, end: { _ in XCTFail() })
        defer { place.close() }
        let screen = Screen()
        screen.buttonFrame = CGRect(x: 620, y: 478, width: 48, height: 48)
        let point = CGPoint(x: 644, y: 502)
        let display = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let dock = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.dockWindow)), frame: display, number: 10)
        let target = ScreenWindow(pid: pid, layer: 0, frame: CGRect(x: 550, y: 360, width: 230, height: 408), number: 11)
        // In the measurement AppKit delivered mouse-down to the normal window beneath the Dock layer.
        var gate = TaskPlaceGate(place: place, resolver: screen, cursor: { point }, windows: { [dock, target] },
                                 screens: { [display] }, read: { process, probe in
            XCTAssertEqual(process, self.pid)
            if case .point(let p) = probe { XCTAssertEqual(p, point) }
            return .window
        })
        gate.recipient = { p in
            XCTAssertEqual(p, point)
            return target.number
        }
        gate.verifyOwners = { process, selected, identifier in
            XCTAssertEqual(process, dock.pid)
            XCTAssertEqual(selected, copy)
            XCTAssertEqual(identifier, self.app.bundleID)
            return { true }
        }
        let click = Action.click(.element(1), button: .left, count: 1, modifiers: [])
        for moment: TaskGateRequest.Moment in [.start, .move(point), .click(point)] {
            let refusal = await gate.refusal(of: .init(app: app, action: click, moment: moment), revision: 0)
            XCTAssertNil(refusal, "\(moment)")
        }
    }
}

extension TaskPlaceTests {
    func testDockClickNeedsUniqueStableWindowOwnersAndAX() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let copy = InstalledApps.Copy(process: pid, bundle: URL(fileURLWithPath: "/Applications/Notes.app"))
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in XCTFail() }, front: { [pid] in pid })
        let place = TaskPlace(app: app, copy: copy, host: host, remote: mac.remote, end: { _ in XCTFail() })
        defer { place.close() }
        let screen = Screen()
        let primary = screen.currentCanvas.displayFrame
        let left = primary.offsetBy(dx: -900, dy: -300)
        let point = CGPoint(x: -400, y: -100)
        screen.buttonFrame = CGRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40)
        let dock = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.dockWindow)), frame: left, number: 10)
        let target = ScreenWindow(pid: pid, layer: 0, frame: left.insetBy(dx: 30, dy: 30), number: 11)
        let other = ScreenWindow(pid: 71, layer: 0, frame: left, number: 12)
        let click = Action.click(.element(1), button: .left, count: 1, modifiers: [])
        var stack = [dock, target], displays = [primary, left], recipient = target.number
        var signed = true, running = true
        var hit: TaskSurface? = .window, element: TaskSurface? = .window
        var change: (() -> Void)?
        var gate = TaskPlaceGate(place: place, resolver: screen, cursor: { point }, windows: { stack },
                                 screens: { displays }, read: { _, probe in
            if case .element = probe { return element }
            change?()
            return hit
        })
        gate.recipient = { p in
            XCTAssertEqual(p, point)
            return recipient
        }
        gate.verifyOwners = { process, _, _ in
            guard signed, process == dock.pid else { return nil }
            return { running }
        }
        func check(_ allowed: Bool, _ action: Action, _ moment: TaskGateRequest.Moment = .start, line: UInt = #line) async {
            if case .start = moment { gate.clickWindow = .init() }
            let result = await gate.refusal(of: .init(app: app, action: action, moment: moment), revision: 0)
            XCTAssertEqual(result, allowed ? nil : .outsideApp, line: line)
        }
        await check(true, click)
        await check(true, click, .move(point))
        await check(true, click, .click(point))
        for id in [0, -1, dock.number, other.number, 1000] {
            recipient = id
            await check(false, click)
        }
        recipient = target.number
        var small = dock, large = dock, spoof = dock, unnumbered = dock, panel = target, duplicate = other
        small.frame = target.frame
        large.frame = left.insetBy(dx: -1, dy: -1)
        spoof.pid = other.pid
        unnumbered.number = 0
        panel.layer = Int(CGWindowLevelForKey(.floatingWindow))
        duplicate.number = target.number
        duplicate.frame = primary
        let menu = ScreenWindow(pid: pid, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)), frame: primary, number: 13)
        for layers in [[small,target], [large,target], [spoof,target], [unnumbered,target], [dock,panel],
                       [dock,other,target], [other,dock,target], [dock,target,duplicate], [dock,dock,target], [dock], [menu,dock,target]] {
            stack = layers
            await check(false, click)
        }
        stack = [dock,target]
        signed = false
        await check(false, click)
        signed = true
        for surface: TaskSurface? in [.panel(pid), .menuBar, .menu, nil] {
            hit = surface
            await check(false, click)
            hit = .window
            element = surface
            await check(false, click)
            element = .window
        }
        for action: Action in [.move(.element(1)), .drag(from: .element(1), to: .element(1)), .scroll(nil, dx: 0, dy: 1),
                               .click(.element(1), button: .right, count: 1, modifiers: []),
                               .click(.element(1), button: .left, count: 2, modifiers: []),
                               .click(.element(1), button: .left, count: 1, modifiers: [.command])] {
            await check(false, action)
        }
        var replacement = target, newDock = dock
        replacement.number += 10
        newDock.number += 10
        for swap in [{ recipient = dock.number }, { running = false }, { displays = [primary] },
                     { stack = [newDock,target] }, { stack = [dock,replacement]; recipient = replacement.number },
                     { stack = [target] }, { stack = [dock,other,target] }] as [() -> Void] {
            change = swap
            await check(false, click)
            change = nil
            stack = [dock,target]
            recipient = target.number
            displays = [primary,left]
            running = true
        }
        await check(true, click)
        stack = [dock,replacement]
        recipient = replacement.number
        await check(false, click, .move(point))
        await check(true, click)
        stack = [replacement]
        await check(false, click, .click(point))
        await check(true, click)
        stack = [dock,replacement]
        await check(false, click, .click(point))
        change = { place.close() }
        await check(false, click)
    }
}
