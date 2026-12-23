import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// The update window, its place and keys, the menu line and the Settings section, with pictures of every state.
@MainActor
final class UpdateWindowTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)

    override func setUp() async throws {
        usePolishInterface()
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        AppearanceStore.shared.set(AppearanceStyle())
    }

    private func makeModel(_ state: UpdateState = .none) throws -> UpdateModel {
        let model = UpdateModel(installed: try XCTUnwrap(UpdateVersion(shortVersion: "0.6.0", build: 30)))
        model.state = state
        return model
    }

    private func settle(_ window: NSWindow, passes: Int = 3, milliseconds: Int = 30) async throws {
        for _ in 0..<passes {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(milliseconds))
        }
    }

    private func texts(_ window: NSWindow) async throws -> [String] {
        AccessibleTexts.enable(true)
        _ = AccessibleTexts.all(in: window) // The first read makes SwiftUI build the tree.
        try await settle(window)
        return AccessibleTexts.all(in: window)
    }

    // MARK: Place

    func testTheWindowAvoidsTheBarAndTheOrb() {
        let width = UpdateWindowView.width
        func corner(_ anchor: CommandBarAnchor, orb: CGPoint?) -> UpdatePlacement {
            let orb = orb.map { CGRect(x: $0.x - 22, y: $0.y - 22, width: 44, height: 44) }
            let taken = UpdatePlacement.taken(in: screen, bar: nil, anchor: anchor, orb: orb)
            let best = UpdatePlacement.best(width: width, in: screen, avoiding: taken)
            let frame = best.frame(size: CGSize(width: width, height: UpdatePlacement.reserve), in: screen)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertFalse(taken.contains { $0.intersects(frame) }, "\(best) covers something")
            return best
        }
        XCTAssertEqual(corner(.center, orb: CGPoint(x: 756, y: 910)), .topRight)
        XCTAssertEqual(corner(.trailing, orb: CGPoint(x: 756, y: 910)), .bottomRight)
        XCTAssertEqual(corner(.center, orb: CGPoint(x: 1470, y: 910)), .bottomRight)
        XCTAssertEqual(corner(.trailing, orb: CGPoint(x: 1470, y: 220)), .topLeft)
    }

    // MARK: The panel

    func testItAsksToBeLeftOutOfRecordingsAndLeavesTheKeyboardAlone() async throws {
        let model = try makeModel(.available(FakeUpdateEnvironment.manifest()))
        let window = UpdateWindowController(model: model, offscreen: true)
        defer { window.panelForTesting.close() }
        window.open(byUser: false)
        let panel = window.panelForTesting
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertLessThan(panel.level.rawValue, NSWindow.Level.statusBar.rawValue, "below the bar and the orb")
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(window.hasKeyboardFromUser)
        XCTAssertFalse(panel.collectionBehavior.contains(.fullScreenAuxiliary), "it doesn't come over a full-screen app by itself")
        XCTAssertTrue(panel.canBecomeKey, "a click takes the keyboard")
        window.close()
        window.open(byUser: true)
        XCTAssertTrue(window.hasKeyboardFromUser)
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    private func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    func testEscapeAndCommandWAreLaterAndReturnIsTheHighlightedButton() throws {
        let update = try FakeUpdateEnvironment.manifest()
        let model = try makeModel()
        let window = UpdateWindowController(model: model, offscreen: true)
        var log: [String] = []
        window.onDismiss = { log.append("later") }
        model.onDownload = { log.append("download") }
        model.onRestart = { log.append("restart") }
        model.onBrowser = { log.append("browser") }
        window.panelForTesting.sendEvent(try key(53, "\u{1b}"))
        window.panelForTesting.sendEvent(try key(13, "w", .command))
        XCTAssertEqual(log, ["later", "later"])
        for (state, expected) in [
            (UpdateState.available(update), "download"), (.ready(update), "restart"), (.failed(update, .download), "download"),
            (.failed(update, .cannotReplace(.notWritable)), "browser"), (.downloading(update, progress: 0.4), nil), (.installing(update), nil),
        ] as [(UpdateState, String?)] {
            log = []
            model.state = state
            window.panelForTesting.sendEvent(try key(36, "\r"))
            XCTAssertEqual(log, expected.map { [$0] } ?? [], state.title)
        }
    }

    func testReturnDoesNotRestartWhileItWaitsOrWithAnotherControlInFocus() throws {
        let model = try makeModel(.ready(FakeUpdateEnvironment.manifest()))
        let window = UpdateWindowController(model: model, offscreen: true)
        var restarts = 0
        model.onRestart = { restarts += 1 }
        model.waitingFor = .task
        window.panelForTesting.sendEvent(try key(36, "\r"))
        model.waitingFor = nil
        model.isFocusElsewhere = true
        XCTAssertFalse(try XCTUnwrap(window.panelForTesting.onEvent)(try key(36, "\r")), "left to the control")
        XCTAssertEqual(restarts, 0)
        model.isFocusElsewhere = false
        window.panelForTesting.sendEvent(try key(36, "\r"))
        XCTAssertEqual(restarts, 1)
    }

    /// The manifest allows 300 characters a point.
    func testLongPointsNeverPushTheButtonsOffTheScreen() async throws {
        let long = String(repeating: "Bardzo długi punkt o zmianach. ", count: 9)
        for blocker in [UpdateBlocker?.none, .presentation] {
            let model = try makeModel(.ready(FakeUpdateEnvironment.manifest(pl: [long, long, long])))
            model.waitingFor = blocker
            model.endsConversation = true
            let window = UpdateWindowController(model: model, offscreen: true)
            defer { window.panelForTesting.close() }
            window.open(byUser: false)
            try await settle(window.panelForTesting)
            XCTAssertLessThanOrEqual(window.panelForTesting.frame.height, UpdatePlacement.reserve)
        }
    }

    func testTheWindowTakesTheHeightItNeeds() async throws {
        let model = try makeModel(.available(FakeUpdateEnvironment.manifest()))
        let window = UpdateWindowController(model: model, offscreen: true)
        defer { window.panelForTesting.close() }
        window.open(byUser: false)
        try await settle(window.panelForTesting)
        let available = window.panelForTesting.frame
        model.state = .failed(try FakeUpdateEnvironment.manifest(), .download)
        try await settle(window.panelForTesting)
        let failed = window.panelForTesting.frame
        XCTAssertLessThan(failed.height, available.height)
        XCTAssertEqual(failed.maxX, available.maxX)
    }

    // MARK: Words

    func testItShowsTheVersionThreePointsAndTheLink() async throws {
        let many = ["Jeden.", "Dwa.", "Trzy.", "Cztery."]
        let model = try makeModel(.available(FakeUpdateEnvironment.manifest(pl: many)))
        let window = UpdateWindowController(model: model, offscreen: true)
        defer { window.panelForTesting.close() }
        window.open(byUser: false)
        let shown = try await texts(window.panelForTesting)
        for text in ["Jest nowa wersja", "Hyperglide 0.6.0 Preview 8", "Co nowego", "Jeden.", "Trzy.", "Pełna lista zmian", "Później", "Pobierz"] {
            XCTAssertTrue(shown.contains { $0.contains(text) }, "\(text) in \(shown)")
        }
        XCTAssertFalse(shown.contains("Cztery."))
        AppLocalization.shared.setSelection(.english)
        let english = try await texts(window.panelForTesting)
        XCTAssertTrue(english.contains { $0.contains("Update directly") }, "\(english)")
        XCTAssertTrue(english.contains("Later"))
    }

    func testARefusedPackageOffersOnlyTryAgainAndClose() async throws {
        let model = try makeModel(.failed(FakeUpdateEnvironment.manifest(), .package(.checksum)))
        let window = UpdateWindowController(model: model, offscreen: true)
        defer { window.panelForTesting.close() }
        window.open(byUser: false)
        let shown = try await texts(window.panelForTesting)
        XCTAssertTrue(shown.contains("Zamknij") && shown.contains("Spróbuj ponownie"), "\(shown)")
        for text in ["Pobierz w przeglądarce", "Pełna lista zmian", "Później"] { XCTAssertFalse(shown.contains(text), text) }

        // The same package after another check, and after a download that failed for another reason.
        model.offersBrowser = false
        for state in [UpdateState.available(try FakeUpdateEnvironment.manifest()), .failed(try FakeUpdateEnvironment.manifest(), .download),
                      .failed(try FakeUpdateEnvironment.manifest(), .cannotReplace(.translocated))] {
            model.state = state
            let shown = try await texts(window.panelForTesting)
            for text in ["Pobierz w przeglądarce", "Pełna lista zmian"] { XCTAssertFalse(shown.contains(text), "\(text) \(state)") }
        }
    }

    func testEveryFailureHasItsOwnWayOn() throws {
        let blockers: [InstallBlocker] = [.notReleaseBuild, .notAnApp, .translocated, .readOnlyVolume, .unsupportedVolume, .notWritable,
                                          .notEnoughSpace, .anotherCopyRunning, .changedOnDisk]
        for failure in blockers.map(UpdateFailure.cannotReplace) + [.download, .install, .package(.checksum), .package(.signature(""))] {
            XCTAssertFalse(failure.message.hasPrefix("update."), "\(failure)")
            XCTAssertTrue(failure.canRetry || failure.leadsToBrowser, "\(failure)")
        }
        for rejection in [PackageRejection.checksum, .signature(""), .team(nil), .notarization] {
            XCTAssertFalse(UpdateFailure.package(rejection).leadsToBrowser, "a refused file is not offered by hand")
        }
        XCTAssertFalse(UpdateFailure.cannotReplace(.readOnlyVolume).canRetry)
    }

    func testTheMenuLineFollowsTheStateAndTheLanguage() throws {
        let settings = AppSettings(defaults: nil)
        var opened = 0
        let status = StatusItemController(settings: settings, hotKeyName: "", onShowPanel: {}, onStopTask: {}, onNewConversation: {},
                                          onSettings: {}, onSetup: {}, onQuit: {}, studioMode: GlideStudioMode(defaults: InMemoryDefaults()),
                                          onShowUpdate: { opened += 1 })
        addTeardownBlock { MainActor.assumeIsolated { status.removeStatusItemForTesting() } }
        usePolishInterface()
        let menu = try XCTUnwrap(status.menuForTesting)
        XCTAssertTrue(menu.items[1].isHidden)
        XCTAssertTrue(menu.items[2].isHidden, "no lonely separator")
        let update = try FakeUpdateEnvironment.manifest()
        for (state, title) in [
            (UpdateState.available(update), "Nowa wersja: 0.6.0 Preview 8…"), (.downloading(update, progress: 0.42), "Pobieram aktualizację: 42%"),
            (.downloading(update, progress: 1), "Sprawdzam pobrany plik…"), (.ready(update), "Aktualizacja gotowa: uruchom ponownie…"),
            (.installing(update), "Instaluję aktualizację…"), (.failed(update, .download), "Aktualizacja się nie udała…"),
        ] {
            status.setUpdate(state)
            XCTAssertEqual(menu.items[1].title, title)
            XCTAssertFalse(menu.items[1].isHidden)
            XCTAssertTrue(menu.items[2].isSeparatorItem && !menu.items[2].isHidden)
        }
        status.setUpdate(.available(update))
        AppLocalization.shared.setSelection(.english)
        XCTAssertEqual(menu.items[1].title, "New Version: 0.6.0 Preview 8…")
        menu.performActionForItem(at: 1)
        XCTAssertEqual(opened, 1)
        status.setUpdate(.none)
        XCTAssertTrue(menu.items[1].isHidden)
    }

    // MARK: Pictures

    /// Every state in Polish and English, on a light and a dark background, plus the Settings section. For a visual check in
    /// `HG_RENDERS` (default `/private/tmp/hyperglide-aktualizacje-ui`).
    func testPicturesOfEveryState() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? "/private/tmp/hyperglide-aktualizacje-ui",
                         isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let update = try FakeUpdateEnvironment.manifest()
        typealias Shot = (name: String, state: UpdateState, waitingFor: UpdateBlocker?, conversation: Bool)
        let shots: [Shot] = [
            ("1-jest-nowa", .available(update), nil, false), ("2-pobieram", .downloading(update, progress: 0.42), nil, false),
            ("3-sprawdzam", .downloading(update, progress: 1), nil, false), ("4-gotowe", .ready(update), nil, false),
            ("5-gotowe-rozmowa", .ready(update), nil, true), ("6-czeka-na-zadanie", .ready(update), .task, false),
            ("7-czeka-na-szkic", .ready(update), .draft, false), ("8-instaluje", .installing(update), nil, false),
            ("9-blad-pobierania", .failed(update, .download), nil, false),
            ("10-blad-brak-praw", .failed(update, .cannotReplace(.notWritable)), nil, false),
            ("11-blad-kontrola", .failed(update, .package(.team(nil))), nil, false),
        ]
        // Reuse one controller so SwiftUI updates one window instead of keeping 24 OrbView panels alive.
        let model = try makeModel(shots[0].state)
        let controller = UpdateWindowController(model: model, offscreen: true)
        controller.open(byUser: false)
        let panel = controller.panelForTesting
        panel.backgroundColor = NSColor(srgbRed: 0.55, green: 0.6, blue: 0.68, alpha: 1)
        defer { panel.close() }
        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            for shot in shots {
                try await picture(shot.state, waitingFor: shot.waitingFor, conversation: shot.conversation,
                                  model: model, controller: controller,
                                  to: folder.appendingPathComponent("okno-\(code)-\(shot.name).png"))
            }
        }
        AppLocalization.shared.setSelection(.polish)
        for preset in [AppearanceStyle.Preset.aurora, .notebook] {
            var look = AppearanceStyle()
            look.apply(preset)
            AppearanceStore.shared.set(look)
            try await picture(.available(update), model: model, controller: controller,
                              to: folder.appendingPathComponent("okno-pl-wyglad-\(preset.rawValue).png"))
        }
    }

    private func picture(_ state: UpdateState, waitingFor: UpdateBlocker? = nil, conversation: Bool = false,
                         model: UpdateModel, controller: UpdateWindowController, to url: URL) async throws {
        model.state = state
        model.waitingFor = waitingFor
        model.endsConversation = conversation
        controller.updateTitle()
        let panel = controller.panelForTesting
        try await settle(panel, passes: 2, milliseconds: 15)
        XCTAssertTrue(panel.uiDebugSnapshot(to: url).hasPrefix("window "))
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000, url.lastPathComponent)
    }

    func testPicturesOfTheSettingsSection() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? "/private/tmp/hyperglide-aktualizacje-ui",
                         isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let update = try FakeUpdateEnvironment.manifest(system: "16.1")
        let checks: [(String, UpdateState, UpdateModel.Check, String?, String?)] = [
            ("spoczynek", .none, .idle, nil, nil),
            ("najnowsza", .none, .answered(.upToDate), "Masz najnowszą wersję.", "You have the latest version."),
            ("jest-nowa", .available(update), .answered(.available(update)), "Jest nowa wersja: 0.6.0 Preview 8.",
             "A new version is available: 0.6.0 Preview 8."),
            ("stary-macos", .none, .answered(.needsNewerSystem(update)), "Jest nowa wersja 0.6.0 Preview 8, ale potrzebuje macOS 16.1 lub nowszego.",
             "A new version, 0.6.0 Preview 8, needs macOS 16.1 or later."),
            ("blad", .none, .answered(.failed), "Nie udało się sprawdzić. Sprawdź połączenie z internetem i spróbuj ponownie.",
             "Couldn’t check. Check your internet connection and try again."),
        ]
        // Reuse one window per language instead of rebuilding SettingsBehaviorSectionView and its preview OrbView 10 times.
        // A fresh hosting view per language avoids stale cached accessibility text on selectable labels across PL/EN switches.
        let settings = AppSettings(defaults: nil)
        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            let model = try makeModel(.none)
            let view = SettingsBehaviorSectionView(settings: settings, loginItem: LoginItemController(service: InertLoginItemService()),
                                                   studio: GlideStudioMode(defaults: InMemoryDefaults()), updates: model)
                .background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: view)
            window.setContentSize(NSSize(width: 640, height: 420))
            defer { window.close() }
            for (name, state, check, polish, english) in checks {
                model.state = state
                model.check = check
                let shown = try await texts(window)
                XCTAssertTrue(shown.contains { $0.contains(language == .polish ? "Wersja 0.6.0 (build 30)" : "Version 0.6.0 (build 30)") }, "\(shown)")
                XCTAssertTrue(shown.contains { $0.contains("GitHub") }, "the privacy sentence")
                if let expected = language == .polish ? polish : english {
                    XCTAssertTrue(shown.contains { $0.contains(expected) }, "\(expected) in \(shown)")
                }
                XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("ustawienia-\(code)-\(name).png")).hasPrefix("window "))
            }
        }
    }
}
