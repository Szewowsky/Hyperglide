import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

@MainActor
final class CleanRecordingTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "CleanRecordingTests.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        L10n.setSelection(.system)
        super.tearDown()
    }

    // MARK: - Source scan strictly for system tooltips (.help / toolTip) on hidden surfaces

    func testHiddenSurfaceSourcesHaveNoSystemTooltips() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let uiDir = repoRoot.appendingPathComponent("Sources/Glide/UI")

        let hiddenFiles = [
            "CaptureMenuVisibility.swift",
            "CommandBarComposerToolbar.swift",
            "CommandPanelController.swift",
            "CommandPanelModel.swift",
            "CommandPanelView.swift",
            "EffortDial.swift",
            "GlyphDictationModel.swift",
            "GlyphDictationView.swift",
            "HybridCommandBar.swift",
            "InWindowHint.swift",
            "MCPPairingSteps.swift",
            "MCPPairingWindow.swift",
            "NoteShelf.swift",
            "OrbBubble.swift",
            "OrbController.swift",
            "OrbDrawing.swift",
            "OrbModelCard.swift",
            "OrbPanel.swift",
            "OrbPlacement.swift",
            "OrbStage.swift",
            "OrbStatus.swift",
            "OrbView.swift",
            "OverlayController.swift",
            "PermissionCard.swift",
            "ShelfSelection.swift",
            "SkillLibrary.swift",
            "SkillPausedView.swift",
            "SkillReviewViews.swift",
            "SkillReviewView.swift",
            "SkillRunView.swift",
            "UpdateModel.swift",
            "UpdateWindow.swift",
            "VoicePill.swift",
        ]

        var violations: [String] = []
        for name in hiddenFiles {
            let url = uiDir.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing hidden surface file: \(name)")
            let content = try String(contentsOf: url, encoding: .utf8)
            for (index, rawLine) in content.components(separatedBy: .newlines).enumerated() {
                let line = Self.stripComments(rawLine)
                if line.contains(".help(") {
                    violations.append("\(name):\(index + 1): forbidden .help(")
                }
                if line.contains("toolTip") {
                    violations.append("\(name):\(index + 1): forbidden toolTip")
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, "System tooltip violations on hidden surfaces:\n" + violations.joined(separator: "\n"))
    }

    private static func stripComments(_ line: String) -> String {
        if let range = line.range(of: "//") {
            return String(line[..<range.lowerBound])
        }
        return line
    }

    // MARK: - InWindowHint placement, overflow suppression, and hover lifecycle

    func testInWindowHintPlacementFlipsOrReturnsNilWhenItDoesNotFit() {
        let bounds = CGSize(width: 400, height: 120)
        let tip = CGSize(width: 120, height: 24)

        // Room above -> places above anchor without covering it.
        let lowerAnchor = CGRect(x: 160, y: 70, width: 28, height: 28)
        let above = InWindowHintPlacement.rect(anchor: lowerAnchor, tipSize: tip, bounds: bounds, preferredEdge: .top)
        XCTAssertNotNil(above)
        if let above {
            XCTAssertLessThanOrEqual(above.maxY, lowerAnchor.minY)
            XCTAssertFalse(above.intersects(lowerAnchor))
            XCTAssertTrue(CGRect(origin: .zero, size: bounds).contains(above))
        }

        // No room above -> flips below anchor.
        let topAnchor = CGRect(x: 160, y: 8, width: 28, height: 28)
        let below = InWindowHintPlacement.rect(anchor: topAnchor, tipSize: tip, bounds: bounds, preferredEdge: .top)
        XCTAssertNotNil(below)
        if let below {
            XCTAssertGreaterThanOrEqual(below.minY, topAnchor.maxY)
            XCTAssertFalse(below.intersects(topAnchor))
            XCTAssertTrue(CGRect(origin: .zero, size: bounds).contains(below))
        }

        // Clamps horizontally near right edge.
        let rightAnchor = CGRect(x: 368, y: 70, width: 26, height: 26)
        let clamped = InWindowHintPlacement.rect(anchor: rightAnchor, tipSize: tip, bounds: bounds, preferredEdge: .top)
        XCTAssertNotNil(clamped)
        if let clamped {
            XCTAssertLessThanOrEqual(clamped.maxX, bounds.width - InWindowHintPlacement.defaultMargin + 0.001)
            XCTAssertTrue(CGRect(origin: .zero, size: bounds).contains(clamped))
        }

        // Does not fit on any side without covering the anchor or clipping -> returns nil (never shown).
        let tinyBounds = CGSize(width: 100, height: 36)
        let centerAnchor = CGRect(x: 35, y: 5, width: 30, height: 26)
        let suppressed = InWindowHintPlacement.rect(anchor: centerAnchor, tipSize: CGSize(width: 140, height: 24), bounds: tinyBounds)
        XCTAssertNil(suppressed, "tooltip that cannot fit cleanly must not be shown")
    }

    func testRestingBarShowsNoTooltipAnywhere() {
        let model = CommandPanelModel(modelID: "sonnet")
        model.hybridBar = false
        model.hotKeyName = "⌥Space"
        let pointer = CommandBarPointer()
        let hintHost = InWindowHintHost(delay: 0)
        let size = CGSize(width: model.width, height: CommandPanelView.restingSize.height)
        let hosting = NSHostingView(rootView: CommandPanelView(model: model, meter: CommandPanelVoiceMeter(), pointer: pointer, hintHost: hintHost))
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -6000, y: -6000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        for x in stride(from: 10.0, to: size.width, by: 16) {
            pointer.location = nil
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            pointer.location = CGPoint(x: x, y: size.height / 2)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertNil(hintHost.active, "resting bar must never show tooltip at x=\(x)")
        }
        window.contentView = nil
    }

    func testInWindowHintHostDelaysShowsLeavesAndDismisses() async {
        let host = InWindowHintHost(delay: 0.05)
        host.windowSize = CGSize(width: 400, height: 120)
        let id = UUID()
        let anchor = CGRect(x: 100, y: 60, width: 26, height: 26)

        host.hoverChanged(id: id, text: "Settings", anchor: anchor, edge: .top, inside: true)
        XCTAssertNil(host.active, "tooltip must wait briefly before appearing")

        // Wait for the hint itself, not a fixed time: a busy machine can be late by far more than the delay.
        let deadline = Date().addingTimeInterval(10)
        while host.active == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(host.active?.text, "Settings")

        host.hoverChanged(id: id, text: "Settings", anchor: anchor, edge: .top, inside: false)
        XCTAssertNil(host.active, "tooltip must hide when pointer leaves")

        // Leaving before delay cancels appearance.
        host.hoverChanged(id: id, text: "Copy", anchor: anchor, edge: .top, inside: true)
        host.hoverChanged(id: id, text: "Copy", anchor: anchor, edge: .top, inside: false)
        try? await Task.sleep(for: .milliseconds(90))
        XCTAssertNil(host.active)

        // Dismiss clears an active tooltip immediately.
        host.showNow(id: id, text: "Copy", anchor: anchor)
        XCTAssertNotNil(host.active)
        host.dismiss()
        XCTAssertNil(host.active)

        // Empty text never shows a tooltip.
        host.showNow(id: id, text: "", anchor: anchor)
        XCTAssertNil(host.active)
    }

    // MARK: - Behavioral tests for app-wide CaptureMenuVisibility guard

    private func makeTestWindow(level: NSWindow.Level = .normal, sharing: NSWindow.SharingType = .readOnly) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 120, height: 80),
                         styleMask: .borderless, backing: .buffered, defer: true)
        w.level = level
        w.sharingType = sharing
        w.isReleasedWhenClosed = false
        return w
    }

    /// A guard over made-up windows.
    private func makeGuard(_ windows: @escaping @MainActor () -> [NSWindow]) -> CaptureMenuVisibility {
        let guardian = CaptureMenuVisibility()
        guardian.windows = windows
        guardian.eventWindow = { nil }
        guardian.keyWindow = { nil }
        guardian.isOnScreen = { _ in true }
        return guardian
    }

    func testAMenuIsAsVisibleAsTheWindowItCameFrom() {
        let bar = makeTestWindow(level: .statusBar, sharing: .none), settings = makeTestWindow()
        let popup = makeTestWindow(level: .popUpMenu), menu = NSMenu()
        var all = [bar, settings]
        let guardian = makeGuard { all }
        defer { guardian.stop() }
        XCTAssertFalse(guardian.isWatchingForTesting, "no observer at rest")

        guardian.eventWindow = { bar }
        guardian.menuOpened(menu)
        XCTAssertTrue(guardian.isWatchingForTesting)
        all.append(popup) // It comes only after the notification.
        guardian.enforce()
        XCTAssertEqual(popup.sharingType, .none)
        guardian.menuClosed(menu)
        XCTAssertFalse(guardian.isWatchingForTesting)

        // macOS uses the same window again.
        guardian.eventWindow = { settings }
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .readOnly)
        // The bar has the keyboard: the event may be an old one, so in doubt hidden.
        guardian.menuClosed(menu)
        guardian.keyWindow = { bar }
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .none)
        guardian.menuClosed(menu)

        // Nobody knows where it came from: opened while a hidden bar is on screen, it stays hidden until closed.
        guardian.eventWindow = { nil }
        guardian.keyWindow = { nil }
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .none)
        bar.sharingType = .readOnly
        guardian.enforce()
        XCTAssertEqual(popup.sharingType, .none, "menu opened while hidden stays hidden until it closes")
        guardian.menuClosed(menu)
        // Reopened once all windows are visible, it is visible and hides again if a window hides.
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .readOnly)
        bar.sharingType = .none
        guardian.enforce()
        XCTAssertEqual(popup.sharingType, .none)
        guardian.menuClosed(menu)
        XCTAssertFalse(guardian.isWatchingForTesting)
    }

    func testMenuOpenedFromHiddenWindowStaysHiddenWhenSourceReveals() {
        let bar = makeTestWindow(level: .statusBar, sharing: .none)
        let popup = makeTestWindow(level: .popUpMenu, sharing: .readOnly)
        let menu = NSMenu()
        let guardian = makeGuard { [bar, popup] }
        defer { guardian.stop() }

        // Opened from a hidden bar: stays hidden even if the bar reveals (e.g. an approval question opens).
        guardian.eventWindow = { bar }
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .none)
        bar.sharingType = .readOnly
        guardian.enforce()
        XCTAssertEqual(popup.sharingType, .none, "menu from a hidden window must stay hidden until closed")
        guardian.menuClosed(menu)

        // Opened from a revealed window: still hides if that source window later becomes hidden.
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .readOnly)
        bar.sharingType = .none
        guardian.enforce()
        XCTAssertEqual(popup.sharingType, .none, "menu from a revealed window must hide when its source hides")
        guardian.menuClosed(menu)
    }

    func testMenusThatDontFollowAWindow() {
        let orb = makeTestWindow(level: .statusBar), bar = makeTestWindow(level: .statusBar, sharing: .none)
        let popup = makeTestWindow(level: .popUpMenu), orbMenu = NSMenu(), iconMenu = NSMenu()
        let guardian = makeGuard { [orb, bar, popup] }
        defer { guardian.stop() }
        guardian.alwaysHide(orbMenu)
        guardian.alwaysShow(iconMenu)

        guardian.eventWindow = { orb }
        guardian.menuOpened(orbMenu)
        XCTAssertEqual(popup.sharingType, .none, "the orb is shown, its menu isn't")
        guardian.menuClosed(orbMenu)
        guardian.eventWindow = { bar }
        guardian.menuOpened(iconMenu)
        XCTAssertEqual(popup.sharingType, .readOnly)
        guardian.menuClosed(iconMenu)
    }

    /// Windows of the app's own that came up meanwhile were hidden for good, or shown without a consent.
    func testNoOtherWindowIsEverTouched() {
        let shelf = makeTestWindow(sharing: .none), sheet = makeTestWindow(level: .modalPanel), alert = makeTestWindow(level: .modalPanel)
        let settings = makeTestWindow(), popup = makeTestWindow(level: .popUpMenu), menu = NSMenu()
        var all = [shelf]
        let guardian = makeGuard { all }
        guardian.sheetParent = { $0 === sheet ? shelf : ($0 === alert ? sheet : nil) }
        defer { guardian.stop() }

        guardian.sheetOpened(on: shelf)
        guardian.sheetOpened(on: sheet)
        let licenses = makeTestWindow(), orb = makeTestWindow(level: .statusBar)
        all += [alert, sheet, licenses, orb, settings, popup] // An alert on the sheet, listed first.
        guardian.enforce()
        XCTAssertEqual([sheet, alert].map(\.sharingType), [.none, .none])
        XCTAssertEqual([licenses, orb, settings].map(\.sharingType), [.readOnly, .readOnly, .readOnly], "opened meanwhile")

        // A menu of Settings while the Shelf's sheet is open stays visible, one inside the sheet doesn't.
        guardian.eventWindow = { settings }
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .readOnly)
        guardian.menuClosed(menu)
        guardian.eventWindow = { sheet }
        guardian.menuOpened(menu)
        XCTAssertEqual(popup.sharingType, .none)
        guardian.menuClosed(menu)
        XCTAssertTrue(guardian.isWatchingForTesting, "the sheets are still open")

        // The consent for the orb is withdrawn while a sheet is open: nothing may bring the orb back.
        orb.sharingType = .none
        guardian.enforce()
        guardian.sheetClosed(on: sheet)
        guardian.sheetClosed(on: shelf)
        XCTAssertFalse(guardian.isWatchingForTesting)
        guardian.eventWindow = { settings }
        guardian.menuOpened(menu)
        XCTAssertEqual(orb.sharingType, .none)
        XCTAssertEqual(shelf.sharingType, .none)
        guardian.menuClosed(menu)
    }

    func testAWindowThatClosesWithItsSheetEndsTheWatch() {
        let shelf = makeTestWindow(sharing: .none)
        let guardian = makeGuard { [shelf] }
        defer { guardian.stop() }
        guardian.sheetOpened(on: shelf)
        guardian.windowClosed(shelf)
        XCTAssertFalse(guardian.isWatchingForTesting)
    }

    // MARK: - A real sheet

    /// Looked at on every turn of the run loop, right before it is drawn: also while it slides in.
    func testARealSheetOfAHiddenWindowIsHiddenFromItsFirstFrame() throws {
        let guardian = CaptureMenuVisibility()
        guardian.start()
        defer { guardian.stop() }
        let parent = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 320, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.sharingType = .none
        parent.alphaValue = 0
        parent.orderFrontRegardless()
        defer { parent.orderOut(nil) }
        // It exists before macOS announces it.
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.alphaValue = 0

        var looks = 0, exposed = 0
        let look = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
            MainActor.assumeIsolated {
                guard sheet.isVisible else { return }
                looks += 1
                if sheet.sharingType != .none { exposed += 1 }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), look, .commonModes)
        defer { CFRunLoopObserverInvalidate(look) }

        parent.beginSheet(sheet)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(guardian.isWatchingForTesting)
        XCTAssertGreaterThan(looks, 0)
        XCTAssertEqual(exposed, 0, "of \(looks) turns")

        parent.endSheet(sheet)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(guardian.isWatchingForTesting)
    }

    // MARK: - Honest badge and Presentation Mode duration text

    func testPrivateBadgeAndPresentationDurationInPolishAndEnglish() throws {
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let mode = GlideStudioMode(defaults: defaults)
        let menuController = StatusItemController(
            settings: settings,
            hotKeyName: "⌥Space",
            onShowPanel: {},
            onStopTask: {},
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onQuit: {},
            studioMode: mode
        )
        addTeardownBlock {
            MainActor.assumeIsolated { menuController.removeStatusItemForTesting() }
        }

        let menu = try XCTUnwrap(menuController.menuForTesting)
        XCTAssertEqual(CaptureMenuVisibility.shared.forcedSharingType(for: menu), NSWindow.SharingType.readOnly,
                       "status bar icon menu contains no user content and stays visible")

        for (lang, badge, duration) in [
            (InterfaceLanguage.polish, "Poproszono o ukrycie", "Do zamknięcia aplikacji"),
            (InterfaceLanguage.english, "Asked macOS to hide", "Until you quit the app"),
        ] {
            settings.interfaceLanguage = lang
            menuController.refreshLocalizedStrings()

            XCTAssertEqual(L10n.tr("bar.confirm.private_badge"), badge)
            XCTAssertEqual(L10n.tr("settings.behavior.presentation_until_quit"), duration)
            XCTAssertEqual(L10n.tr("menu.presentation_mode.until_quit"), duration)

            if #available(macOS 14.4, *) {
                let presentationItem = try XCTUnwrap(menu.items.first { $0.title == L10n.tr("menu.presentation_mode") })
                XCTAssertEqual(presentationItem.subtitle, duration)
            } else {
                let presentationItem = try XCTUnwrap(menu.items.first { $0.title.contains(L10n.tr("menu.presentation_mode")) })
                XCTAssertTrue(presentationItem.title.contains(duration))
            }
        }
    }

    // MARK: - Orb & Bubble capture toggles

    func testOrbAndBubbleCaptureTogglesAreSessionOnlyAndIsolatedFromPresentationMode() {
        let mode = GlideStudioMode(defaults: defaults)
        XCTAssertFalse(mode.showOrbInCapture)
        XCTAssertFalse(mode.showBubbleInCapture)
        XCTAssertFalse(mode.showConfirmationInCapture)
        XCTAssertNil(defaults.persistentDomain(forName: suiteName))

        mode.isManual = true
        mode.isRecording = true
        XCTAssertFalse(mode.showOrbInCapture, "Presentation Mode must not show the orb")
        XCTAssertFalse(mode.showBubbleInCapture, "Presentation Mode must not show the bubble")
        XCTAssertFalse(mode.showConfirmationInCapture, "Presentation Mode must not show approval questions")

        mode.showOrbInCapture = true
        mode.showBubbleInCapture = true
        mode.showConfirmationInCapture = true
        XCTAssertNil(defaults.persistentDomain(forName: suiteName), "capture toggles must never persist")

        let restarted = GlideStudioMode(defaults: defaults)
        XCTAssertFalse(restarted.showOrbInCapture)
        XCTAssertFalse(restarted.showBubbleInCapture)
        XCTAssertFalse(restarted.showConfirmationInCapture)
    }

    func testOrbControllerAppliesOrbAndBubbleCaptureTogglesWithoutExposingModelCardOrMenu() {
        let mode = GlideStudioMode(defaults: defaults)
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let bar = CommandPanelController(
            settings: settings,
            offscreen: true,
            studioMode: mode
        )
        let orb = OrbController(
            bar: bar,
            settings: settings,
            defaults: defaults,
            offscreen: true,
            studioMode: mode,
            toggleBar: {},
            openAppearance: {}
        )

        XCTAssertEqual(orb.orbPanelForTesting.sharingType, .none)
        XCTAssertEqual(orb.bubblePanelForTesting.sharingType, .none)
        XCTAssertEqual(orb.cardPanelForTesting.sharingType, .none)

        mode.showOrbInCapture = true
        XCTAssertEqual(orb.orbPanelForTesting.sharingType, .readOnly)
        XCTAssertEqual(orb.bubblePanelForTesting.sharingType, .none)
        XCTAssertEqual(orb.cardPanelForTesting.sharingType, .none)
        XCTAssertEqual(CaptureMenuVisibility.shared.forcedSharingType(for: orb.makeMenu()), NSWindow.SharingType.none,
                       "orb context menu must always stay hidden even when orb is allowed in capture")

        mode.showBubbleInCapture = true
        XCTAssertEqual(orb.orbPanelForTesting.sharingType, .readOnly)
        XCTAssertEqual(orb.bubblePanelForTesting.sharingType, .readOnly)
        XCTAssertEqual(orb.cardPanelForTesting.sharingType, .none)

        mode.showOrbInCapture = false
        XCTAssertEqual(orb.orbPanelForTesting.sharingType, .none)
        XCTAssertEqual(orb.bubblePanelForTesting.sharingType, .readOnly)
        XCTAssertEqual(orb.cardPanelForTesting.sharingType, .none)

        mode.showBubbleInCapture = false
        XCTAssertEqual(orb.bubblePanelForTesting.sharingType, .none)
        XCTAssertEqual(orb.cardPanelForTesting.sharingType, .none)
    }

    func testOrbSurfacePreservesSharingTypeAcrossLetThroughReplacement() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
        let surface = OrbSurface(content: view, size: CGSize(width: 80, height: 80), offscreen: true)
        surface.panel.sharingType = .readOnly
        surface.hold()
        surface.release()
        XCTAssertEqual(surface.panel.sharingType, .readOnly)

        surface.panel.sharingType = .none
        surface.hold()
        surface.release()
        XCTAssertEqual(surface.panel.sharingType, .none)
    }

    func testBehaviorSettingsOrbAndBubbleFootersInPolishAndEnglish() {
        XCTAssertEqual(SettingsBehaviorSectionView.recordingOrbFooterKey(allowCapture: false),
                       "settings.behavior.recording_orb_footer_off")
        XCTAssertEqual(SettingsBehaviorSectionView.recordingOrbFooterKey(allowCapture: true),
                       "settings.behavior.recording_orb_footer_on")
        XCTAssertEqual(SettingsBehaviorSectionView.recordingBubbleFooterKey(allowCapture: false),
                       "settings.behavior.recording_bubble_footer_off")
        XCTAssertEqual(SettingsBehaviorSectionView.recordingBubbleFooterKey(allowCapture: true),
                       "settings.behavior.recording_bubble_footer_on")
        XCTAssertEqual(SettingsBehaviorSectionView.recordingConfirmationFooterKey(allowCapture: false),
                       "settings.behavior.recording_confirmation_footer_off")
        XCTAssertEqual(SettingsBehaviorSectionView.recordingConfirmationFooterKey(allowCapture: true),
                       "settings.behavior.recording_confirmation_footer_on")

        for lang in [InterfaceLanguage.polish, InterfaceLanguage.english] {
            L10n.setSelection(lang)
            for key in [
                "settings.behavior.recording_orb_toggle",
                "settings.behavior.recording_orb_footer_on",
                "settings.behavior.recording_orb_footer_off",
                "settings.behavior.recording_bubble_toggle",
                "settings.behavior.recording_bubble_footer_on",
                "settings.behavior.recording_bubble_footer_off",
                "settings.behavior.recording_confirmation_toggle",
                "settings.behavior.recording_confirmation_footer_on",
                "settings.behavior.recording_confirmation_footer_off",
            ] {
                let value = L10n.tr(key)
                XCTAssertFalse(value.isEmpty, "\(lang.rawValue): \(key)")
                XCTAssertNotEqual(value, key, "\(lang.rawValue): missing \(key)")
                XCTAssertFalse(value.contains("—"), "\(lang.rawValue): em-dash in \(key)")
            }
            let orbOn = L10n.tr("settings.behavior.recording_orb_footer_on")
            let bubbleOn = L10n.tr("settings.behavior.recording_bubble_footer_on")
            let confirmOn = L10n.tr("settings.behavior.recording_confirmation_footer_on")
            let confirmOff = L10n.tr("settings.behavior.recording_confirmation_footer_off")
            XCTAssertNotEqual(orbOn, L10n.tr("settings.behavior.recording_orb_footer_off"))
            XCTAssertNotEqual(bubbleOn, L10n.tr("settings.behavior.recording_bubble_footer_off"))
            XCTAssertNotEqual(confirmOn, confirmOff)
            XCTAssertTrue(confirmOff.localizedCaseInsensitiveContains("macOS"))
            if lang == .polish {
                XCTAssertEqual(L10n.tr("settings.behavior.recording_confirmation_toggle"),
                               "Pokaż pytania o zgodę w nagraniach i transmisjach")
                XCTAssertFalse(orbOn.localizedCaseInsensitiveContains("pytanie o zgodę zostają ukryte"))
                XCTAssertFalse(bubbleOn.localizedCaseInsensitiveContains("pytanie o zgodę zostają ukryte"))
                XCTAssertTrue(orbOn.localizedCaseInsensitiveContains("osobny przełącznik"))
                XCTAssertTrue(bubbleOn.localizedCaseInsensitiveContains("osobny przełącznik"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("wiadomości"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("odbiorców"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("nazwy plików"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("zamknięciu"))
            } else {
                XCTAssertEqual(L10n.tr("settings.behavior.recording_confirmation_toggle"),
                               "Show approval questions in recordings & streams")
                XCTAssertFalse(orbOn.localizedCaseInsensitiveContains("approval prompts stay hidden"))
                XCTAssertFalse(bubbleOn.localizedCaseInsensitiveContains("approval prompts stay hidden"))
                XCTAssertTrue(orbOn.localizedCaseInsensitiveContains("separate switch"))
                XCTAssertTrue(bubbleOn.localizedCaseInsensitiveContains("separate switch"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("message"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("recipients"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("file names"))
                XCTAssertTrue(confirmOn.localizedCaseInsensitiveContains("quit"))
            }
        }
    }

    // MARK: - Evidence renders (PL & EN) when HG_P9_04_EVIDENCE is set

    func testRenderEvidencePreviews() async throws {
        guard let dir = ProcessInfo.processInfo.environment["HG_P9_04_EVIDENCE"], !dir.isEmpty else {
            throw XCTSkip("Set HG_P9_04_EVIDENCE to write preview PNGs.")
        }
        let folder = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            let mode = GlideStudioMode(defaults: defaults)
            let loginItem = LoginItemController(service: InertLoginItemService())

            // 1. Real Settings > Behavior view (full height), plus a cropped view focused on Recording & Presentation Mode.
            let behaviorFullHeight: CGFloat = 1750
            let fullBehavior = SettingsBehaviorSectionView(settings: settings, loginItem: loginItem, studio: mode)
                .frame(width: 680, height: behaviorFullHeight)
                .background(SettingsTheme.canvas)
                .environment(\.colorScheme, .dark)
                .followsLook()
            let fullURL = folder.appendingPathComponent("settings-behavior-full-\(code).png")
            try savePNG(of: fullBehavior, size: CGSize(width: 680, height: behaviorFullHeight), to: fullURL)
            try cropPNG(from: fullURL, rect: CGRect(x: 0, y: 500, width: 680, height: 680),
                        to: folder.appendingPathComponent("settings-behavior-\(code).png"))

            // 2. Command bar with in-window tooltip visible over Settings gear (via real hoverChanged).
            let barModel = CommandPanelModel(modelID: "claude-sonnet-4-5")
            barModel.hybridBar = false
            barModel.panelIsKey = true
            let barSize = CGSize(width: 520, height: 120)
            let barHint = InWindowHintHost(delay: 0)
            barHint.windowSize = barSize
            barHint.hoverChanged(id: "settings-btn", text: L10n.tr("bar.toolbar.settings_help"),
                                 anchor: CGRect(x: lang == .polish ? 320 : 344, y: 48, width: 26, height: 26),
                                 edge: .top, inside: true)
            let barView = CommandPanelView(model: barModel, meter: CommandPanelVoiceMeter(),
                                           pointer: CommandBarPointer(), hintHost: barHint)
                .padding(16)
                .frame(width: 552, height: 152, alignment: .bottom)
                .background(Color(white: 0.08))
                .environment(\.colorScheme, .dark)
                .followsLook()
            try savePNG(of: barView, size: CGSize(width: 552, height: 152),
                        to: folder.appendingPathComponent("bar-hint-\(code).png"))

            // 3. Resting command bar (220×36) verifying zero tooltip overlap.
            let restingModel = CommandPanelModel(modelID: "sonnet")
            restingModel.hybridBar = false
            restingModel.hotKeyName = "⌥Space"
            let restingPointer = CommandBarPointer()
            let restingHint = InWindowHintHost(delay: 0)
            restingPointer.location = CGPoint(x: 110, y: 18)
            let restingView = CommandPanelView(model: restingModel, meter: CommandPanelVoiceMeter(),
                                               pointer: restingPointer, hintHost: restingHint)
                .padding(12)
                .frame(width: 244, height: 60)
                .background(Color(white: 0.08))
                .environment(\.colorScheme, .dark)
                .followsLook()
            try savePNG(of: restingView, size: CGSize(width: 244, height: 60),
                        to: folder.appendingPathComponent("bar-resting-no-hint-\(code).png"))

            // 4. NoteShelf with an entry and in-window tooltip visible over Edit button.
            let archiveDir = FileManager.default.temporaryDirectory.appendingPathComponent("hg-p9-04-shelf-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: archiveDir) }
            let archive = NoteArchive(root: archiveDir)
            let shelf = NoteShelf(archive: archive, studioMode: mode, offscreen: true) { _ in .init() }
            let note = ClipNote(kind: .text, source: "Safari", caption: lang == .polish ? "Lista do odcinka" : "Episode notes",
                                quote: lang == .polish ? "Pokaż kulkę na nagraniu bez menu." : "Show the orb on stream without its menu.")
            try await shelf.save(note)
            shelf.selectedID = note.id
            let shelfSize = CGSize(width: 720, height: 440)
            let shelfHint = InWindowHintHost(delay: 0)
            shelfHint.windowSize = shelfSize
            shelfHint.hoverChanged(id: "edit-btn", text: L10n.tr("notes.detail.edit_help"),
                                   anchor: CGRect(x: 658, y: 24, width: 22, height: 22),
                                   edge: .bottom, inside: true)
            let shelfView = NoteShelfView(shelf: shelf, hintHost: shelfHint)
                .frame(width: shelfSize.width, height: shelfSize.height)
                .environment(\.colorScheme, .dark)
                .followsLook()
            try savePNG(of: shelfView, size: shelfSize,
                        to: folder.appendingPathComponent("shelf-hint-\(code).png"))

            // 5. OrbStage with Stop, Opener and in-window tooltip visible.
            let stageModel = OrbStageModel()
            stageModel.state = .acting
            stageModel.showsStop = true
            stageModel.showsOpener = true
            stageModel.label = .init(text: L10n.tr("orb.state.acting"), symbol: "cursorarrow.rays")
            let orbSize = OrbStage.windowSize(stageModel.body)
            let orbHint = InWindowHintHost(delay: 0)
            orbHint.windowSize = orbSize
            orbHint.hoverChanged(id: "stop-btn", text: L10n.tr("bar.stop.help"),
                                 anchor: CGRect(x: orbSize.width / 2 - 70, y: orbSize.height / 2 - 14, width: 28, height: 28),
                                 edge: .top, inside: true)
            let orbView = OrbStage(model: stageModel, hintHost: orbHint)
                .frame(width: orbSize.width, height: orbSize.height)
                .background(Color(white: 0.12))
                .environment(\.colorScheme, .dark)
            try savePNG(of: orbView, size: orbSize,
                        to: folder.appendingPathComponent("orb-hint-\(code).png"))
        }
    }

    private func savePNG<V: View>(of view: V, size: CGSize, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: .darkAqua)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -5000, y: -5000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isOpaque = true
        window.backgroundColor = NSColor(white: 0.08, alpha: 1)
        window.contentView = host
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            XCTFail("Could not create bitmap rep for \(url.lastPathComponent)")
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: url)
        window.contentView = nil
    }

    private func cropPNG(from sourceURL: URL, rect: CGRect, to destinationURL: URL) throws {
        let image = try XCTUnwrap(NSImage(contentsOf: sourceURL))
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scale = CGFloat(cg.width) / image.size.width
        let pixelRect = CGRect(x: rect.minX * scale, y: rect.minY * scale,
                               width: rect.width * scale, height: rect.height * scale)
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let cropped = try XCTUnwrap(cg.cropping(to: pixelRect))
        let rep = NSBitmapImageRep(cgImage: cropped)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: destinationURL)
    }
}
