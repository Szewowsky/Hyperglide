import AppKit
import QuartzCore
import SwiftUI
import XCTest
import GlideCore
@testable import Glide

/// The "Appearance" section: every control saves its part of the look at once.
@MainActor
final class SettingsAppearanceTests: XCTestCase {
    private final class Permissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    private var suites: [String] = []

    override func setUp() async throws { AccessibleTexts.enable(true) }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        AppearanceStore.shared.follow(AppSettings(defaults: nil))
        AppearanceStore.shared.set(AppearanceStyle())
        L10n.setSelection(.system)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.settings-look-\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func open(_ settings: AppSettings, size: NSSize) async throws -> (SettingsWindowController, NSWindow) {
        APIKeyStore.shared.usesKeychain = false
        AppearanceStore.shared.follow(settings)
        let controller = SettingsWindowController(
            settings: settings, claudeStatus: { ClaudeStatus() }, permissions: Permissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: InertHotKeyRegistrar()), autosavesFrame: false)
        let window = controller.windowForTesting
        window.alphaValue = 0
        window.setContentSize(size)
        controller.selectSection(.appearance)
        try await settle(window)
        return (controller, window)
    }

    private func settle(_ window: NSWindow, milliseconds: Int = 120) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// The accessibility elements of the window that answer to a press and carry `label`.
    private func elements(_ label: String, in window: NSWindow) -> [NSObject] {
        var found: [NSObject] = [], seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            let role = (read("accessibilityRole") as? NSAccessibility.Role) ?? (read("accessibilityRole") as? String).map(NSAccessibility.Role.init)
            if read("accessibilityLabel") as? String == label || read("accessibilityTitle") as? String == label, role != .staticText, role != .group { found.append(object) }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            (object as? NSView)?.subviews.forEach(visit)
        }
        window.contentView.map(visit)
        return found
    }

    private func press(_ label: String, in window: NSWindow, line: UInt = #line) async throws {
        _ = AccessibleTexts.all(in: window) // The first read makes SwiftUI build the tree.
        let element = try XCTUnwrap(elements(label, in: window).first, "no control named \(label)", line: line)
        _ = element.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await settle(window, milliseconds: 260) // A change of color is saved once it settles.
    }

    private func views<Kind: NSView>(_ kind: Kind.Type, in view: NSView?) -> [Kind] {
        guard let view else { return [] }
        return (view as? Kind).map { [$0] } ?? view.subviews.flatMap { views(kind, in: $0) }
    }

    func testEachControlChangesTheSavedLook() async throws {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.interfaceLanguage = .polish
        let (controller, window) = try await open(settings, size: SettingsWindowController.defaultContentSize)
        defer { controller.forceCloseForTesting() }

        for preset in AppearanceStyle.Preset.allCases.reversed() where preset != .hyperglide {
            try await press(AppearanceCopy.name(preset), in: window)
            XCTAssertEqual(settings.appearance.preset, preset)
        }
        settings.appearance.apply(.aurora)
        try await settle(window)
        XCTAssertTrue(elements("Przywróć zestaw", in: window).isEmpty)

        for palette in AppearanceStyle.Palette.allCases {
            try await press(AppearanceCopy.name(palette), in: window)
            XCTAssertEqual(settings.appearance.palette, palette)
        }
        for orb in AppearanceStyle.Orb.allCases {
            try await press(AppearanceCopy.name(orb), in: window)
            XCTAssertEqual(settings.appearance.orb, orb)
        }
        for shape in AppearanceStyle.OrbShape.allCases {
            try await press(AppearanceCopy.name(shape), in: window)
            XCTAssertEqual(settings.appearance.orbShape, shape)
        }
        for line in AppearanceStyle.Line.allCases {
            try await press(AppearanceCopy.name(line), in: window)
            XCTAssertEqual(settings.appearance.line, line)
        }
        for weight in AppearanceStyle.Weight.allCases {
            try await press(AppearanceCopy.name(weight), in: window)
            XCTAssertEqual(settings.appearance.weight, weight)
        }
        for motion in AppearanceStyle.Motion.allCases {
            try await press(AppearanceCopy.name(motion), in: window)
            XCTAssertEqual(settings.appearance.motion, motion)
        }
        try await press("Na tle", in: window)
        XCTAssertTrue(settings.appearance.captionPlate)
        try await press("Sam tekst", in: window)
        XCTAssertFalse(settings.appearance.captionPlate)
        try await press("Pokazuj kulkę", in: window)
        XCTAssertFalse(settings.appearance.showsOrb)
        try await press("Pokazuj kulkę", in: window)
        XCTAssertTrue(settings.appearance.showsOrb)

        // The preset chosen before all this comes back, and the orb stays as chosen on its own.
        XCTAssertNil(settings.appearance.preset)
        XCTAssertTrue(AccessibleTexts.all(in: window).contains("Własny, na bazie: Aurora"))
        try await press("Przywróć zestaw", in: window)
        XCTAssertEqual(settings.appearance.preset, .aurora)
        XCTAssertEqual(settings.appearance.orb, AppearanceStyle.Orb.allCases.last)

        XCTAssertEqual(AppSettings(defaults: defaults).appearance, settings.appearance, "saved at once")
    }

    func testTheSizeSliderAndTheColorWellSave() async throws {
        let settings = AppSettings(defaults: makeDefaults())
        settings.interfaceLanguage = .polish
        let (controller, window) = try await open(settings, size: SettingsWindowController.defaultContentSize)
        defer { controller.forceCloseForTesting() }

        _ = AccessibleTexts.all(in: window)
        let increase = NSSelectorFromString("accessibilityPerformIncrement")
        let slider = try XCTUnwrap(elements("Wielkość", in: window).first { $0.responds(to: increase) })
        let before = settings.appearance.orbSize
        _ = slider.perform(increase)
        try await settle(window, milliseconds: 300)
        XCTAssertGreaterThan(settings.appearance.orbSize, before)
        XCTAssertEqual(settings.appearance.orbSize, settings.appearance.orbSize.rounded(), "whole points")

        let well = try XCTUnwrap(views(NSColorWell.self, in: window.contentView).first)
        well.color = NSColor(srgbRed: 1, green: 0, blue: 0.5, alpha: 1)
        _ = well.sendAction(well.action, to: well.target)
        try await settle(window, milliseconds: 300)
        XCTAssertEqual(settings.appearance.palette, .custom)
        XCTAssertEqual(settings.appearance.customHex, "#ff0080")
    }

    func testACustomColorNearAWarningGetsAQuietNote() {
        func note(_ hex: String, palette: AppearanceStyle.Palette = .custom) -> String? {
            var style = AppearanceStyle(customHex: hex)
            style.palette = palette
            return AppearanceCopy.clash(of: style)
        }
        XCTAssertEqual(note("#ff6b29"), L10n.tr("settings.appearance.color.near_notice"))
        XCTAssertEqual(note("#ff3b38"), L10n.tr("settings.appearance.color.near_error"))
        for calm in ["#0270fd", "#5fc944", "#b054ff", "#ffee00", "#808080"] { XCTAssertNil(note(calm), calm) }
        XCTAssertNil(note("#ff6b29", palette: .logo))
        XCTAssertNil(note("#0270fd", palette: .flamingo))
    }

    func testTheSectionAtRestDrawsNoOrbFrames() async throws {
        let settings = AppSettings(defaults: makeDefaults())
        for size in [SettingsWindowController.minimumContentSize, SettingsWindowController.defaultContentSize] {
            OrbView.drawnFrames = 0
            let (controller, window) = try await open(settings, size: size)
            defer { controller.forceCloseForTesting() }
            let scroll = try XCTUnwrap(views(NSScrollView.self, in: window.contentView).first)
            let document = try XCTUnwrap(scroll.documentView)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: (document.frame.height - scroll.contentView.bounds.height) / 2))
            scroll.reflectScrolledClipView(scroll.contentView)
            _ = controller.debugSnapshot(to: FileManager.default.temporaryDirectory.appendingPathComponent("rest-\(UUID().uuidString).png"))
            try await settle(window, milliseconds: 900)
            XCTAssertGreaterThan(OrbView.drawnFrames, 0, "the orbs were drawn at all")
            let before = OrbView.drawnFrames
            try await settle(window, milliseconds: 700)
            XCTAssertEqual(OrbView.drawnFrames, before, "\(Int(size.width)): nothing moves at rest")
        }
    }

    /// Also when a frame comes late: the orb stops where it passes its still pose, not after a fixed time.
    func testAPlayedCardLandsInItsStillPoseWithoutAJump() throws {
        for (orb, stall) in [(AppearanceStyle.Orb.drop, 0.0), (.drop, 0.15), (.buddy, 0), (.buddy, 0.15)] {
            let clock = OrbClock(), colors = AppearanceStyle().colors
            var date = Date(timeIntervalSinceReferenceDate: 0), pose = OrbPose()
            func follow(_ state: OrbState, still: Bool) { clock.follow(orb: orb, state: state, colors: colors, still: still, keepsLevel: true) }
            func run(_ state: OrbState, _ seconds: Double) {
                follow(state, still: false)
                for _ in 0..<Int(seconds * 60) { date += 1.0 / 60; pose = clock.frame(at: date).0 }
            }
            follow(.thinking, still: true)
            let still = clock.frame(at: date).0
            XCTAssertEqual(clock.pace, .rest)
            run(.idle, 0.24)
            for level in [0.35, 0.85, 0.5, 0.95, 0.6, 0.25] { run(.listening(level: level), 0.17) }
            follow(.idle, still: false)
            follow(.thinking, still: true)
            var frames = 0
            while clock.pace != .rest, frames < 600 {
                let before = pose
                frames += 1
                date += frames == 40 ? 1.0 / 60 + stall : 1.0 / 60
                pose = clock.frame(at: date).0
                if clock.pace == .rest {
                    XCTAssertEqual(pose, still, "\(orb)")
                    XCTAssertEqual(before.tilt, still.tilt, accuracy: 1.5, "\(orb) \(stall)")
                    XCTAssertEqual(before.shift, still.shift, accuracy: 20, "\(orb) \(stall)")
                    if orb == .drop { XCTAssertGreaterThan(cos(before.orbit - still.orbit), 0.99, "\(orb) \(stall)") }
                }
            }
            XCTAssertLessThan(frames, 330, "\(orb) \(stall) comes to rest")
        }
    }

    func testAStillOrbKeepsThePoseOfAStateThatWouldMove() async throws {
        func frames(isStill: Bool) async throws -> Int {
            let host = NSHostingView(rootView: OrbView(style: AppearanceStyle(orb: .drop), state: .thinking, isStill: isStill, showsSign: false).padding(24))
            host.frame = NSRect(x: 0, y: 0, width: 92, height: 92)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            try await settle(window, milliseconds: 300)
            let before = OrbView.drawnFrames
            try await settle(window, milliseconds: 400)
            return OrbView.drawnFrames - before
        }
        let still = try await frames(isStill: true)
        let moving = try await frames(isStill: false)
        XCTAssertEqual(still, 0)
        XCTAssertGreaterThan(moving, 3)
    }

    /// What `body` costs: evaluated bodies, rebuilt layers, orb frames, saves, and the longest and the usual event in ms.
    private func work(_ name: String, of settings: AppSettings, in window: NSWindow, events: Int,
                      settling: Int = 700, _ event: (Int) throws -> Void) async throws -> [AppearanceWork.Part: Int] {
        var saves = -1, times: [Double] = []
        let saving = settings.$appearance.sink { _ in saves += 1 }
        defer { saving.cancel() }
        AppearanceWork.counts = [:]
        OrbView.drawnFrames = 0
        for index in 0..<events {
            let start = CACurrentMediaTime()
            try event(index)
            window.contentView?.layoutSubtreeIfNeeded()
            CATransaction.flush()
            times.append((CACurrentMediaTime() - start) * 1000)
            try await Task.sleep(for: .milliseconds(8))
        }
        let during = AppearanceWork.counts, frames = OrbView.drawnFrames
        // The longest the main thread was busy while everything catches up.
        var longest = 0.0, last = CACurrentMediaTime()
        let end = last + Double(settling) / 1000
        while last < end {
            try await Task.sleep(for: .milliseconds(1))
            let now = CACurrentMediaTime()
            longest = max(longest, (now - last) * 1000)
            last = now
        }
        func line(_ counts: [AppearanceWork.Part: Int]) -> String {
            [AppearanceWork.Part.section, .stage, .wallpaper, .thumbnail, .layers].map { "\($0) \(counts[$0] ?? 0)" }.joined(separator: ", ")
        }
        times.sort()
        print("WORK \(name): during [\(line(during)), orb frames \(frames)] settled [\(line(AppearanceWork.counts)), orb frames \(OrbView.drawnFrames)]",
              "saves \(saves), ms per event: median \(String(format: "%.1f", times[times.count / 2])) p95 \(String(format: "%.1f", times[times.count * 95 / 100])) max \(String(format: "%.1f", times.last ?? 0)),",
              "longest block after \(String(format: "%.1f", longest))")
        savesOfLastWork = saves
        return during
    }
    private var savesOfLastWork = 0

    func testWorkPerEvent() async throws {
        let settings = AppSettings(defaults: makeDefaults())
        settings.interfaceLanguage = .polish
        let (controller, window) = try await open(settings, size: SettingsWindowController.defaultContentSize)
        defer { controller.forceCloseForTesting() }
        window.orderFrontRegardless()
        try await settle(window, milliseconds: 900)

        let well = try XCTUnwrap(views(NSColorWell.self, in: window.contentView).first)
        var during = try await work("60 color events", of: settings, in: window, events: 60) { index in
            well.color = NSColor(srgbRed: CGFloat(index) / 60, green: 0.3, blue: 1 - CGFloat(index) / 60, alpha: 1)
            _ = well.sendAction(well.action, to: well.target)
        }
        XCTAssertEqual(during[.section] ?? 0, 0, "only the stage follows a color being dragged")
        XCTAssertLessThanOrEqual(during[.thumbnail] ?? 0, 2)
        XCTAssertLessThanOrEqual(during[.layers] ?? 0, 62)
        XCTAssertLessThanOrEqual(savesOfLastWork, 2, "one save when it settles, not one per event")
        XCTAssertEqual(settings.appearance.palette, .custom)
        _ = AccessibleTexts.all(in: window)
        let increase = NSSelectorFromString("accessibilityPerformIncrement"), decrease = NSSelectorFromString("accessibilityPerformDecrement")
        let slider = try XCTUnwrap(elements("Wielkość", in: window).first { $0.responds(to: increase) })
        during = try await work("60 size events", of: settings, in: window, events: 60) { index in
            _ = slider.perform(index / 4 % 2 == 0 ? increase : decrease)
        }
        XCTAssertEqual((during[.section] ?? 0) + (during[.thumbnail] ?? 0) + (during[.layers] ?? 0), 0, "only the stage's orb follows the size")
        func click(_ preset: AppearanceStyle.Preset) throws {
            let card = try XCTUnwrap(elements(AppearanceCopy.name(preset), in: window).first)
            _ = card.perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        during = try await work("one preset click", of: settings, in: window, events: 1) { _ in try click(.aurora) }
        XCTAssertEqual(during[.layers], 1, "the mark on the stage")
        XCTAssertEqual(settings.appearance.preset, .aurora)
        _ = try await work("12 quick preset clicks", of: settings, in: window, events: 12) { try click(AppearanceStyle.Preset.allCases[$0 % 6]) }
        let palette = try XCTUnwrap(elements(AppearanceCopy.name(AppearanceStyle.Palette.lime), in: window).first)
        let line = try XCTUnwrap(elements(AppearanceCopy.name(AppearanceStyle.Line.glow), in: window).first)
        _ = try await work("palette, line, size at once", of: settings, in: window, events: 3) { index in
            _ = index == 2 ? slider.perform(increase) : [palette, line][index].perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        XCTAssertEqual(settings.appearance.palette, .lime)
        XCTAssertEqual(settings.appearance.line, .glow)
        let scroll = try XCTUnwrap(views(NSScrollView.self, in: window.contentView).first)
        during = try await work("60 scroll steps", of: settings, in: window, events: 60) { index in
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(index) * 10))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        XCTAssertEqual(during.values.reduce(0, +), 0, "scrolling redraws nothing")
        for section in [SettingsSection.behavior, .appearance, .behavior, .appearance] {
            _ = try await work("switch to \(section)", of: settings, in: window, events: 1) { _ in controller.selectSection(section) }
        }
    }

    /// Pictures for a visual check in `HG_RENDERS` (default `/private/tmp/hyperglide-appearance-renders`): two sizes and
    /// languages, several looks, scrolled to the top and to the bottom.
    func testRendersAtBothSizes() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? "/private/tmp/hyperglide-appearance-renders", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var custom = AppearanceStyle(preset: .notebook, customHex: "#ff6b29", captionPlate: true, orb: .wave, orbShape: .tile, orbSize: 64)
        custom.palette = .custom
        var hidden = AppearanceStyle(preset: .ink, showsOrb: false)
        hidden.line = .glow
        let looks: [(name: String, language: InterfaceLanguage, style: AppearanceStyle)] = [
            ("hyperglide", .polish, AppearanceStyle()), ("aurora", .english, AppearanceStyle(preset: .aurora)),
            ("custom", .polish, custom), ("hidden", .english, hidden),
        ]
        for look in looks {
            let settings = AppSettings(defaults: makeDefaults())
            settings.interfaceLanguage = look.language
            settings.appearance = look.style
            for size in [SettingsWindowController.minimumContentSize, SettingsWindowController.defaultContentSize] {
                let (controller, window) = try await open(settings, size: size)
                defer { controller.forceCloseForTesting() }
                XCTAssertLessThanOrEqual(try XCTUnwrap(window.contentView).fittingSize.width, size.width, "\(look.name) fits")
                if look.name == "custom" { try await press("Jasne tło", in: window) }
                try await settle(window, milliseconds: 900)
                let name = "\(look.name)-\(Int(size.width))"
                XCTAssertTrue(controller.debugSnapshot(to: folder.appendingPathComponent("\(name)-top.png")).hasPrefix("window "))
                let scroll = try XCTUnwrap(views(NSScrollView.self, in: window.contentView).first)
                let document = try XCTUnwrap(scroll.documentView)
                XCTAssertLessThanOrEqual(document.frame.width, scroll.contentView.bounds.width + 1, "nothing runs off the side")
                for (step, share) in [("middle", 0.5), ("bottom", 1.0)] {
                    let end = document.frame.height - scroll.contentView.bounds.height
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: end * share))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await settle(window, milliseconds: 150)
                    XCTAssertTrue(controller.debugSnapshot(to: folder.appendingPathComponent("\(name)-\(step).png")).hasPrefix("window "))
                }
            }
        }
    }

    func testTheOrbHiddenWhileAColorSettlesStaysHidden() async throws {
        let settings = AppSettings(defaults: nil)
        let editor = AppearanceEditor(settings: settings)
        editor.open()
        editor.drag(replays: true) { $0.customHex = "#ff8800"; $0.palette = .custom }
        settings.appearance.showsOrb = false
        editor.close()
        XCTAssertFalse(settings.appearance.showsOrb)
        XCTAssertEqual(settings.appearance.customHex, "#ff8800")
    }
}
