import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// Remote access on the screen: in Settings, beside the orb and in the menu bar. Pictures go to `HG_RENDERS`. No window appears on
/// the desktop.
@MainActor
final class RemoteAccessViewTests: XCTestCase {
    private var root: URL!
    private var mac: RemoteMac!
    private var remote: RemoteAccess { mac.remote }
    private var folder: URL!

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appending(path: "rv-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? root.path, isDirectory: true)
        for url in [root!, folder!] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        mac = try RemoteMac(root)
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        mac.close()
        try FileManager.default.removeItem(at: root)
    }

    private func settle(_ window: NSWindow) async throws {
        _ = AccessibleTexts.all(in: window)
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func element(_ name: String, in window: NSWindow) -> NSObject? { Self.element(name, in: window) }

    static func element(_ name: String, in window: NSWindow) -> NSObject? {
        var found: NSObject?, seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard found == nil, seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ key: String) -> Any? { object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil }
            if read("accessibilityLabel") as? String == name || read("accessibilityTitle") as? String == name,
               read("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue { return found = object }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            (object as? NSView)?.subviews.forEach(visit)
        }
        window.contentView.map(visit)
        return found
    }

    // MARK: Settings

    private func open(_ connections: MCPConnections) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.contentView = NSHostingView(rootView: MCPConnectionsView(connections: connections, pickApp: { nil })
            .background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
        window.setContentSize(NSSize(width: 456, height: 700))
        return window
    }

    /// In both languages, in the narrowest window. `texts` are whole texts, in the language of the moment.
    private func look(_ name: String, _ texts: @MainActor () -> [String], not absent: @MainActor () -> [String] = { [] }, buttons: @MainActor () -> [String] = { [] }) async throws {
        let window = open(mac.connections)
        defer { window.close() }
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            AccessibleTexts.enable(true)
            remote.appear()
            try await settle(window)
            let shown = AccessibleTexts.all(in: window)
            for text in texts() + [L10n.tr("remote.title"), L10n.tr("tasks.apps.title")] {
                XCTAssertTrue(shown.contains { $0.contains(text) }, "\(name)-\(tag): \(text) in \(shown)")
            }
            for text in absent() { XCTAssertFalse(shown.contains { $0.contains(text) }, "\(name)-\(tag): \(text)") }
            for text in buttons() { XCTAssertNotNil(element(text, in: window), "\(name)-\(tag): button \(text)") }
            XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("dostep-\(name)-\(tag).png")).hasPrefix("window "))
        }
        AppLocalization.shared.setSelection(.polish)
    }

    private func tr(_ keys: String...) -> [String] { keys.map { L10n.tr($0) } }
    private static let effects = ["remote.effect.screen", "remote.effect.step", "remote.effect.mouse"]

    func testEveryStateInSettings() async throws {
        let everything = ["consent", "app", "model", "control", "asking"].map { "remote.missing.\($0)" }
        func ready(_ keys: String...) -> String { L10n.format("remote.ready", keys.map { L10n.tr("remote.ready." + $0) }.joined(separator: ", ")) }

        // Everything is there: how long, and what it means.
        try await look("czas", { [self] in tr("remote.off", "remote.length", "remote.length.hour", "remote.length.eight", "remote.length.until_off")
            + Self.effects.map { L10n.tr($0) } + [L10n.format("remote.effect.start", "Notatki")] },
            not: { [self] in tr("remote.missing.detail", "remote.turn_off.detail") }, buttons: { [self] in tr("remote.turn_on") })

        mac.settings.confirmEveryChange = true
        mac.taskApps.remove(RemoteMac.notes.id)
        try await look("brakuje", { [self] in [L10n.plural("remote.missing", 2), ready("consent", "model", "control")]
            + tr("remote.missing.detail", "remote.missing.app", "remote.missing.app.detail", "remote.missing.asking", "remote.missing.asking.detail") },
            not: { [self] in tr("remote.missing.model", "remote.missing.consent", "remote.length") },
            buttons: { [self] in tr("tasks.apps.add", "remote.missing.asking.action") })

        mac.connections.set(.tasks, false, for: mac.known, input: nil, now: 100, voiceOver: false)
        mac.obstacle = .planLimit
        mac.mayControl = false
        try await look("brakuje-wszystkich", { [L10n.plural("remote.missing", 5)] + everything.flatMap { [L10n.tr($0), L10n.tr($0 + ".detail")] } },
                       not: { [L10n.format("remote.ready", "")] .map { String($0.prefix(6)) } },
                       buttons: { [self] in tr("remote.missing.consent.action", "tasks.apps.add", "remote.missing.model.action", "remote.missing.control.action", "remote.missing.asking.action") })
        mac.connections.disconnect(mac.known)
        try await look("bez-polaczenia", { [self] in tr("remote.missing.consent", "remote.missing.connection.detail") },
                       not: { [self] in tr("remote.missing.consent.detail") }, buttons: { [self] in tr("remote.missing.connection.action") })
    }

    /// The four forms of the missing app: none, none checked, and none that can take tasks.
    func testAnAppThatIsThereButNotUsable() async throws {
        mac.close()
        mac = try RemoteMac(root, needsCheck: true)
        mac.taskApps.remove(RemoteMac.notes.id)
        XCTAssertEqual(mac.taskApps.list.add(RemoteMac.calendar), .added)
        mac.taskApps.refresh()
        try await look("niesprawdzone", { [L10n.plural("remote.missing", 1), L10n.tr("remote.missing.unchecked"), L10n.format("remote.missing.unchecked.detail", "Kalendarz")] },
                       not: { [self] in tr("remote.missing.app") }, buttons: { [L10n.format("tasks.apps.check.named", "Kalendarz")] })
        mac.uninstall(RemoteMac.calendar)
        mac.taskApps.refresh()
        try await look("nieprzydatne", { [self] in tr("remote.missing.app", "remote.missing.app.unusable") }, not: { [self] in tr("remote.missing.app.detail") })
        mac.install(RemoteMac.calendar)
        XCTAssertTrue(mac.taskApps.list.setChecked(true, for: RemoteMac.calendar.id, at: "/Programy testowe/Calendar.app"))
        mac.taskApps.refresh()
        mac.obstacle = .modelNotReady
        try await look("sprawdzona", { [self] in tr("remote.missing.model") + [L10n.tr("remote.ready.app")] })
        mac.close()
        mac = try RemoteMac(root)
        mac.obstacle = .modelNotReady
        try await look("starszy-macos", { [self] in tr("remote.missing.model") + [L10n.tr("remote.ready.app.allowed")] })
    }

    func testOnInSettings() async throws {
        mac.taskApps.add(URL(fileURLWithPath: "/Programy testowe/com.apple.mail.app"))
        mac.turnOn()
        mac.pass(seconds: 18 * 60)
        await remote.check()
        func time() -> String { (remote.endDate ?? .distantPast).formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.shared.language.locale)) }
        try await look("wlaczony", { [self] in [L10n.plural("remote.left", 42), L10n.format("remote.ends.at", time()), L10n.format("remote.effect.start", "Notatki, Mail")]
            + tr("remote.on", "remote.turn_off.detail") + Self.effects.map { L10n.tr($0) } },
            not: { [self] in tr("remote.length", "remote.missing.detail") }, buttons: { [self] in tr("remote.turn_off.a11y") })
        remote.turnOff()
        mac.turnOn(.untilOff)
        try await look("do-wylaczenia", { [self] in tr("remote.on", "remote.length.until_off", "remote.ends.until_off") }, buttons: { [self] in tr("remote.turn_off.a11y") })
        remote.turnOff()
        let window = open(mac.connections)
        defer { window.close() }
        AccessibleTexts.enable(true)
        try await settle(window)
        mac.canKeepScreenOn = false
        mac.turnOn()
        try await settle(window)
        XCTAssertTrue(AccessibleTexts.all(in: window).contains { $0.contains(L10n.tr("remote.problem.screen")) })
    }

    /// Settings only offer it. Looking at them turns nothing on.
    func testAnOrdinaryCopyOffersItAndIsOff() async throws {
        mac.close()
        mac = try RemoteMac(root, isAvailable: nil)
        try await look("zwykla-kopia", { [self] in tr("remote.off", "remote.length.hour") }, not: { [self] in tr("remote.unreleased", "remote.turn_off.detail") },
                       buttons: { [self] in tr("remote.turn_on") })
        XCTAssertNil(remote.status)
        XCTAssertEqual(mac.screensKept, 0)
    }

    /// In a copy without it nobody has to turn anything off for something that can't be turned on.
    func testACopyWithoutItSaysSo() async throws {
        mac.close()
        mac = try RemoteMac(root, isAvailable: false)
        mac.settings.confirmEveryChange = true
        try await look("niedostepny", { [self] in tr("remote.unreleased", "remote.off") },
                       not: { [self] in tr("remote.missing.detail", "remote.missing.asking", "remote.length", "remote.turn_on") })
    }

    func testTheButtonsLeadWhereTheyShould() async throws {
        mac.obstacle = .modelNotReady
        mac.mayControl = false
        mac.settings.confirmEveryChange = true
        let window = open(mac.connections)
        defer { window.close() }
        AccessibleTexts.enable(true)
        remote.appear()
        try await settle(window)
        for key in ["remote.missing.model.action", "remote.missing.control.action"] {
            _ = try XCTUnwrap(element(L10n.tr(key), in: window), key).perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        XCTAssertEqual(mac.shown, [.ai, .permissions])
        // Fewer questions, also for the user's own tasks: only by a deliberate press.
        remote.stopAsking(input: .init(kind: .key, timestamp: 100), now: 100, voiceOver: false)
        XCTAssertTrue(mac.settings.confirmEveryChange)
        remote.stopAsking(input: RemoteMac.click, now: 100, voiceOver: false)
        XCTAssertFalse(mac.settings.confirmEveryChange)
        XCTAssertEqual(remote.missing, [.model, .control])
    }

    // MARK: The orb

    private struct Orb {
        let orb: OrbController
        let bar: CommandPanelController
    }

    private let laptop = OrbScreen(id: "laptop", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visible: CGRect(x: 0, y: 60, width: 1512, height: 889), notch: 664...848, notchHeight: 32)
    private var mouse = CGPoint.zero

    private func orb() -> Orb {
        let studio = GlideStudioMode(defaults: InMemoryDefaults())
        let bar = CommandPanelController(settings: mac.settings, offscreen: true, studioMode: studio)
        let orb = OrbController(bar: bar, settings: mac.settings, defaults: InMemoryDefaults(), offscreen: true, screens: { [laptop] in [laptop] }, studioMode: studio,
                                toggleBar: { bar.toggle() }, openAppearance: {})
        orb.mouseLocation = { [unowned self] in mouse }
        orb.announce = { _ in }
        orb.reduceMotion = { true }
        orb.sleep = { _ in try await Task.sleep(for: .seconds(600)) }
        orb.follow(remote)
        orb.start()
        return Orb(orb: orb, bar: bar)
    }

    private func turns() async { for _ in 0..<4 { try? await Task.sleep(for: .milliseconds(8)) } }

    private func send(_ type: NSEvent.EventType, at point: CGPoint, time: TimeInterval = 0, to window: OrbPanel) throws {
        mouse = point
        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [], timestamp: time,
                                                          windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }

    /// Slowly, so it stays where it is put.
    private func drag(_ orb: OrbController, to point: CGPoint) throws {
        let start = orb.center, window = orb.orbPanelForTesting
        try send(.leftMouseDown, at: start, to: window)
        for step in 1...6 {
            let part = min(1, CGFloat(step) / 2)
            try send(.leftMouseDragged, at: CGPoint(x: start.x + (point.x - start.x) * part, y: start.y + (point.y - start.y) * part), time: TimeInterval(step * 100), to: window)
        }
        try send(.leftMouseUp, at: point, time: 700, to: window)
    }

    func testTheOrbShowsItAllTheTimeAndTurnsItOffWithoutTheKeyboard() async throws {
        let made = orb(), orb = made.orb
        let size = orb.orbPanelForTesting.frame.size, center = orb.center
        XCTAssertNil(orb.stage.access)
        mac.turnOn()
        await turns()
        XCTAssertEqual(orb.stage.access, .init(minutes: 60))
        XCTAssertEqual(orb.center, center)
        XCTAssertGreaterThan(orb.orbPanelForTesting.frame.height, size.height, "the row fits in the window")
        mac.pass(seconds: 60)
        await remote.check()
        await turns()
        XCTAssertEqual(orb.stage.access?.minutes, 59)

        // Also while a task works, asks and answers, and with the bar open beside it.
        for phase in [AgentPhase.thinking, .acting, .idle] {
            made.bar.agentPhaseChanged(phase)
            await turns()
            XCTAssertNotNil(orb.stage.access, "\(phase)")
        }
        let window = orb.orbPanelForTesting
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        AccessibleTexts.enable(true)
        try await settle(window)
        let row = try XCTUnwrap(orb.accessFrame)
        let button = try XCTUnwrap(element("Wyłącz zdalny dostęp", in: window))
        let frame = try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSRect)
        XCTAssertTrue(row.contains(frame), "\(row) has \(frame)")
        XCTAssertGreaterThanOrEqual(frame.height, 24)
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        await turns()
        assertOff(made, size, center)
    }

    private func assertOff(_ made: Orb, _ size: NSSize, _ center: CGPoint, line: UInt = #line) {
        let orb = made.orb
        XCTAssertFalse(remote.isAccessOn, line: line)
        XCTAssertFalse(orb.orbPanelForTesting.isKeyWindow, line: line)
        XCTAssertFalse(made.bar.isVisible, "the press isn't one on the orb", line: line)
        XCTAssertNil(orb.stage.access, line: line)
        XCTAssertNil(orb.accessFrame, line: line)
        XCTAssertEqual(orb.orbPanelForTesting.frame.size, size, "as it was", line: line)
        XCTAssertEqual(orb.center, center, line: line)
    }

    /// With the mouse alone. The window is there for this one test, wholly transparent, and takes nobody's clicks.
    func testAClickOnTheRowTurnsItOff() async throws {
        let made = orb(), orb = made.orb, window = orb.orbPanelForTesting
        let size = window.frame.size, center = orb.center
        mac.turnOn()
        await turns()
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await settle(window)
        let row = try XCTUnwrap(orb.accessFrame), place = CGPoint(x: row.maxX - 30, y: row.midY)
        for (type, time) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseUp, 0.05)] {
            mouse = place
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: place), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime + time,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            XCTAssertFalse(orb.stage.isPressed)
            await turns()
        }
        assertOff(made, size, center)
    }

    /// For a moment the agent's pointer goes through the window, and so does the user's press. It turns the access off all the same: by
    /// where it was, not by where the pointer is once the press is dealt with.
    func testTheButtonWorksWhileTheAgentsPointerGoesThrough() async throws {
        // A window of Hyperglide's own below the orb. It never comes up on the desktop.
        let below = NSPanel(contentRect: NSRect(x: 200, y: 100, width: 900, height: 700), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        below.isReleasedWhenClosed = false
        defer { below.close() }
        for isOwnWindow in [false, true] {
            if remote.isAccessOn { remote.turnOff() }
            let made = orb(), orb = made.orb
            var press: ((NSEvent) -> Void)?, watched = 0
            orb.watchPresses = { press = $0; watched += 1; return [] }
            mac.turnOn()
            await turns()
            XCTAssertEqual(watched, 1, "while the row is there")
            let row = try XCTUnwrap(orb.accessFrame), button = CGPoint(x: row.maxX - 30, y: row.midY), text = CGPoint(x: row.minX + 40, y: row.midY)
            let away = CGPoint(x: row.midX, y: row.minY - 200)
            func click(_ point: CGPoint, pointer: CGPoint, tag: Int64 = 0) throws {
                mouse = pointer
                let event: NSEvent
                if isOwnWindow, tag == 0 {
                    event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: below.convertPoint(fromScreen: point), modifierFlags: [],
                                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: below.windowNumber, context: nil,
                                                             eventNumber: 1, clickCount: 1, pressure: 1))
                    XCTAssertTrue(event.window === below)
                } else {
                    let made = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: ScreenGeometry.quartzPoint(fromCocoa: point), mouseButton: .left))
                    made.setIntegerValueField(.eventSourceUserData, value: tag)
                    made.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
                    event = try XCTUnwrap(NSEvent(cgEvent: made))
                    XCTAssertNil(event.window)
                }
                press?(event)
            }
            // The window takes its own presses, so one elsewhere means nothing.
            try click(button, pointer: button)
            XCTAssertTrue(remote.isAccessOn)
            UIAgentPointer.postWillMove(to: ScreenGeometry.quartzPoint(fromCocoa: button), duration: 0)
            XCTAssertTrue(orb.isLettingThrough)
            try click(button, pointer: button, tag: SyntheticInput.eventTag)
            try click(text, pointer: button)
            try click(away, pointer: button)
            XCTAssertTrue(remote.isAccessOn, "neither the agent nor a press beside the button, wherever the pointer is by now")
            try click(button, pointer: away)
            XCTAssertFalse(remote.isAccessOn, "own window: \(isOwnWindow)")
        }
    }

    /// Wherever the orb stands, the button stays in its place when a label, an answer or the card of the model comes.
    func testNothingCoversTheRowOrMovesIt() async throws {
        let made = orb(), orb = made.orb, bar = made.bar
        mac.turnOn(.eightHours)
        await turns()
        for point in [CGPoint(x: 756, y: 900), CGPoint(x: 756, y: 500), CGPoint(x: 80, y: 90), CGPoint(x: 1440, y: 90), CGPoint(x: 1440, y: 910), CGPoint(x: 700, y: 130), CGPoint(x: 756, y: 150)] {
            try drag(orb, to: point)
            await turns()
            let row = try XCTUnwrap(orb.accessFrame), place = "\(point)"
            XCTAssertLessThan(hypot(orb.center.x - point.x, orb.center.y - point.y), 45, place)
            XCTAssertTrue(laptop.visible.contains(row), place)
            XCTAssertFalse(row.intersects(orb.orbFrame), place)
            XCTAssertTrue(orb.orbPanelForTesting.frame.contains(row), "\(place): \(row) in \(orb.orbPanelForTesting.frame)")

            bar.agentTaskStarted("Zadanie")
            bar.agentPhaseChanged(.thinking)
            await turns()
            let label = try XCTUnwrap(orb.labelFrame, place)
            XCTAssertEqual(orb.accessFrame, row, place)
            XCTAssertFalse(label.intersects(row), place)
            XCTAssertFalse(label.intersects(orb.orbFrame), place)
            XCTAssertTrue(laptop.visible.contains(label), place)
            XCTAssertTrue(orb.orbPanelForTesting.frame.contains(label), place)

            bar.agentSaid(String(repeating: "Długa odpowiedź. ", count: 12))
            bar.agentPhaseChanged(.idle)
            await turns()
            XCTAssertTrue(orb.isBubbleShown, place)
            let margin = OrbBubbleCard.margin
            func card(_ panel: OrbPanel) -> CGRect { panel.frame.insetBy(dx: margin, dy: margin) }
            let top = orb.bubblePanelForTesting.frame.maxY - margin
            let answer = CGRect(x: orb.bubblePanelForTesting.frame.minX + margin, y: laptop.visible.minY, width: orb.bubble.width, height: top - laptop.visible.minY)
            XCTAssertFalse(answer.intersects(row), "\(place): \(answer) over \(row)")
            XCTAssertEqual(orb.accessFrame, row, place)
            bar.clearConversation()
            await turns()
        }
    }

    /// One place at a time: in the bar while it is open, also when it covers the orb.
    func testTheRowMovesIntoTheOpenBar() async throws {
        let made = orb(), orb = made.orb, bar = made.bar
        let following = remote.$status.sink { bar.model.remoteAccess = $0 }
        defer { following.cancel() }
        mac.turnOn()
        await turns()
        XCTAssertNotNil(orb.stage.access)
        for isTyping in [false, true] {
            if isTyping { bar.focusInput() } else { bar.show() }
            await turns()
            XCTAssertTrue(bar.model.showsAccess)
            XCTAssertNil(orb.stage.access)
            bar.hide()
            await turns()
            XCTAssertNotNil(orb.stage.access, "back under the orb")
        }
        // The card with the model takes the place of the bar, beside the row that came back.
        bar.show()
        await turns()
        orb.openCard()
        await turns()
        XCTAssertTrue(orb.isCardOpen)
        XCTAssertNotNil(orb.stage.access)
        orb.closeCard()
        // The bar stands right on the orb.
        let frame = try { bar.show(); return try XCTUnwrap(bar.barFrame) }()
        try drag(orb, to: CGPoint(x: frame.midX, y: frame.midY))
        await turns()
        XCTAssertTrue(bar.isVisible)
        XCTAssertTrue(orb.isOrbOnScreen == false || bar.barFrame?.intersects(orb.orbFrame) == false)
        XCTAssertTrue(bar.model.showsAccess, "seen in the bar")
        bar.hide()
        await turns()
        XCTAssertTrue(orb.isOrbOnScreen)
        XCTAssertNotNil(orb.stage.access)
        // The wave has no room for it, so it stays under the orb and the wave under it.
        bar.show()
        bar.setListening(true, pushToTalk: true)
        await turns()
        XCTAssertNotNil(orb.stage.access)
        bar.setListening(false)
        bar.hide()
    }

    func testTheRowIsTheOnlyThingThatChangesTheOrb() async throws {
        let made = orb(), orb = made.orb
        func places() -> [CGRect] { [orb.orbPanelForTesting.frame, orb.orbFrame, made.bar.orbFrame() ?? .null] }
        let before = places()
        mac.turnOn()
        await turns()
        XCTAssertNotEqual(places()[0], before[0])
        remote.turnOff()
        await turns()
        XCTAssertEqual(places(), before)
    }

    /// The button takes the rest, so the time is never cut.
    func testTheRowHasRoomForItsTime() {
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            let button = NSHostingView(rootView: Text(L10n.tr("remote.turn_off")).font(.system(size: 12, weight: .medium))).fittingSize.width + 18
            for minutes in [nil] + [1, 7, 11, 41, 48, 100, 444, 480] as [Int?] {
                let text = NSHostingView(rootView: OrbAccessRow.text(minutes: minutes)).fittingSize.width
                let needed = 12 + 18 + 7 + text + 10 + button + 5
                XCTAssertGreaterThanOrEqual(OrbAccessRow.width(minutes: minutes), needed - 0.5, "\(language) \(minutes ?? 0)")
                XCTAssertLessThan(OrbAccessRow.width(minutes: minutes), OrbAccessRow.widest)
            }
        }
    }

    func testPicturesOfTheOrb() async throws {
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            for (name, minutes, label) in [("", 42, nil), ("-8h", 480, nil), ("-do-wylaczenia", nil, nil), ("-krok", 41, "Klikam „Plan odcinka”")] as [(String, Int?, String?)] {
                let model = OrbStageModel()
                model.access = .init(minutes: minutes)
                model.label = label.map { .init(text: $0, symbol: "cursorarrow.rays", beyond: OrbAccessRow.height + OrbStage.labelGap) }
                if label != nil {
                    model.state = .acting
                    model.showsStop = true
                }
                let size = OrbStage.windowSize(model.body, hasAccess: true)
                XCTAssertLessThanOrEqual(OrbAccessRow.width(minutes: minutes) + 2 * OrbStage.margin, size.width, "\(tag) \(name)")
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.backgroundColor = NSColor(red: 0.24, green: 0.2, blue: 0.5, alpha: 1)
                window.contentView = NSHostingView(rootView: OrbStage(model: model))
                window.setContentSize(size)
                try await settle(window)
                XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("kulka-dostep\(name)-\(tag).png")).hasPrefix("window "))
            }
        }
    }

    // MARK: The menu bar

    /// Also when the orb is hidden.
    func testTheMenuBarShowsItAndTurnsItOff() async throws {
        let made = orb()
        made.orb.hide()
        let status = StatusItemController(settings: mac.settings, hotKeyName: "", onShowPanel: {}, onStopTask: {}, onNewConversation: {}, onSettings: {}, onSetup: {}, onQuit: {},
                                          studioMode: GlideStudioMode(defaults: InMemoryDefaults()), onTurnOffAccess: { [unowned self] in remote.turnOff() })
        defer { status.removeStatusItemForTesting() }
        let following = remote.$status.sink { status.setAccess($0) }
        defer { following.cancel() }
        let menu = try XCTUnwrap(status.menuForTesting)
        func visible() -> [String] { menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title) }
        let everything = menu.items, before = visible(), width = try XCTUnwrap(status.buttonImageForTesting).size.width
        XCTAssertFalse(before.contains { $0.contains("dalny dostęp") })
        XCTAssertEqual(status.buttonToolTipForTesting, "Hyperglide")

        mac.turnOn()
        XCTAssertEqual(Array(visible().dropFirst().prefix(2)), ["Zdalny dostęp: jeszcze 60 min", "Wyłącz zdalny dostęp"], "at the top")
        let icon = try XCTUnwrap(status.buttonImageForTesting)
        XCTAssertGreaterThan(icon.size.width, width, "the sign beside the icon")
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(status.buttonToolTipForTesting, "Hyperglide, zdalny dostęp włączony")
        status.setListening(true)
        XCTAssertEqual(status.buttonToolTipForTesting, "Mikrofon słucha, zdalny dostęp włączony")
        XCTAssertGreaterThan(try XCTUnwrap(status.buttonImageForTesting).size.width, width)
        status.setListening(false)
        for (language, tag) in [(InterfaceLanguage.english, "en"), (.polish, "pl")] {
            AppLocalization.shared.setSelection(language)
            status.refreshLocalizedStrings()
            XCTAssertTrue(visible().contains(language == .english ? "Remote Access: 60 Min Left" : "Zdalny dostęp: jeszcze 60 min"), tag)
            let image = try XCTUnwrap(status.buttonImageForTesting)
            let picture = NSImage(size: NSSize(width: image.size.width * 4, height: image.size.height * 4), flipped: false) { rect in
                NSColor.white.setFill()
                rect.fill()
                image.draw(in: rect)
                return true
            }
            let data = try XCTUnwrap(picture.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
            try data.write(to: folder.appendingPathComponent("menu-ikona-\(tag).png"))
        }

        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Wyłącz zdalny dostęp" }))
        XCTAssertFalse(remote.isAccessOn)
        XCTAssertEqual(visible(), before)
        XCTAssertEqual(menu.items, everything, "not even a hidden line is left")
        XCTAssertEqual(try XCTUnwrap(status.buttonImageForTesting).size.width, width)
        XCTAssertEqual(status.buttonToolTipForTesting, "Hyperglide")
        mac.turnOn(.untilOff)
        XCTAssertTrue(visible().contains("Zdalny dostęp: do wyłączenia"))
    }
}
