import AppKit
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// The first run's pages, the window that follows them, and the picker of the bar and the orb.
@MainActor
final class OnboardingLookTests: XCTestCase {
    private final class Permissions: PermissionsProviding {
        var states: [PermissionKind: PermissionState] = [:]
        func state(_ kind: PermissionKind) -> PermissionState { states[kind] ?? .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { state(kind) }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    private var suites: [String] = []

    override func setUp() async throws { AccessibleTexts.enable(true) }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        AppearanceStore.shared.follow(AppSettings(defaults: nil))
        AppearanceStore.shared.set(AppearanceStyle())
        L10n.setSelection(.system)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.onboarding-look-\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    private func makeSettings(_ defaults: UserDefaults? = nil, language: InterfaceLanguage = .polish) -> AppSettings {
        let settings = AppSettings(defaults: defaults ?? makeDefaults(), preferredLanguages: ["en-US"])
        settings.interfaceLanguage = language
        settings.cliInstallCheck = { _ in false }
        AppearanceStore.shared.follow(settings)
        return settings
    }

    private func makeOnboarding(_ settings: AppSettings, permissions: Permissions? = nil,
                                claude: ClaudeStatus = ClaudeStatus(),
                                yieldToPreviousApp: @escaping @MainActor () -> Void = {}) -> OnboardingWindowController {
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let controller = OnboardingWindowController(
            settings: settings, claudeStatus: { claude }, permissions: permissions ?? Permissions(), hotKeyName: "⌃⌥Space", keys: keys,
            codexStatusProvider: { nil }, codexAccount: { CodexAccountMark(revision: 0, signedIn: false) },
            makeProviderState: {
                UIProviderSetupState(testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                                     listProviderModels: { _, _ in [] }, openCodeSignIn: { .absent })
            },
            yieldToPreviousApp: yieldToPreviousApp)
        controller.windowForTesting.alphaValue = 0
        controller.windowForTesting.ignoresMouseEvents = true
        return controller
    }

    private func settle(_ window: NSWindow, milliseconds: Int = 120) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func texts(in window: NSWindow) async throws -> [String] {
        _ = AccessibleTexts.all(in: window) // The first read makes SwiftUI build the tree.
        try await settle(window, milliseconds: 60)
        return AccessibleTexts.all(in: window)
    }

    /// Presses the control VoiceOver reads as `label`.
    private func press(_ label: String, in window: NSWindow, line: UInt = #line) async throws {
        _ = AccessibleTexts.all(in: window)
        var found: NSObject?, seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard found == nil, seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            let role = (read("accessibilityRole") as? NSAccessibility.Role) ?? (read("accessibilityRole") as? String).map(NSAccessibility.Role.init)
            if read("accessibilityLabel") as? String == label || read("accessibilityTitle") as? String == label, role != .staticText, role != .group {
                found = object
                return
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            (object as? NSView)?.subviews.forEach(visit)
        }
        window.contentView.map(visit)
        _ = try XCTUnwrap(found, "no control named \(label)", line: line).perform(NSSelectorFromString("accessibilityPerformPress"))
        try await settle(window, milliseconds: 80)
    }

    // MARK: The pages

    func testTheFirstRunGoesThroughSevenStepsAndBack() async throws {
        let settings = makeSettings()
        let controller = makeOnboarding(settings)
        let window = controller.windowForTesting, pager = controller.pagerForTesting
        var clock: TimeInterval = 100
        pager.now = { clock }
        defer { window.close() }
        try await settle(window)

        XCTAssertEqual(pager.page, .climate)
        var shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Jaki klimat?"), "\(shown)")
        XCTAssertTrue(shown.contains("1 z 7"))
        XCTAssertFalse(shown.contains("Wstecz"))
        XCTAssertFalse(shown.contains("Zaczynamy"), "the other pages are out of VoiceOver's reach")
        XCTAssertFalse(shown.contains("Nagrywanie ekranu"))

        clock += 0.5
        try await press("Dalej", in: window)
        XCTAssertEqual(pager.page, .presence)
        shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Jak mam być na ekranie?"), "\(shown)")
        XCTAssertTrue(shown.contains("2 z 7"))

        clock += 0.5
        try await press("Dalej", in: window)
        XCTAssertEqual(pager.page, .ai)
        shown = try await texts(in: window)
        for text in ["3 z 7", "Z jakim AI mam pracować?", "Pomiń na razie", "Pomiń konfigurację"] {
            XCTAssertTrue(shown.contains(text), "\(text) missing in \(shown)")
        }

        try await press("Wstecz", in: window)
        try await press("Wstecz", in: window)
        XCTAssertEqual(pager.page, .climate)
        try await press("Pomiń", in: window)
        XCTAssertEqual(pager.page, .presence, "Skip skips one step at a time")
        XCTAssertFalse(settings.hasCompletedOnboarding)
        XCTAssertEqual(settings.aiActivationState, .unconfigured, "skipping the look skips no AI")
    }

    func testReturnGoesOnButNeverStarts() async throws {
        let settings = makeSettings()
        settings.skipAI()
        let controller = makeOnboarding(settings)
        var finished = 0
        controller.onFinish = { finished += 1 }
        let window = controller.windowForTesting, pager = controller.pagerForTesting
        var clock: TimeInterval = 100
        pager.now = { clock }
        defer { window.close() }
        try await settle(window)
        func pressReturn() async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                       context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            _ = window.performKeyEquivalent(with: event)
            try await settle(window, milliseconds: 80)
        }
        clock += 0.5
        try await pressReturn()
        XCTAssertEqual(pager.page, .presence)
        clock += 0.5
        try await pressReturn()
        XCTAssertEqual(pager.page, .ai)
        pager.go(to: .trial)
        try await settle(window)
        XCTAssertTrue(controller.flowForTesting.canStart)
        clock += 0.5
        try await pressReturn()
        XCTAssertEqual(finished, 0)
        XCTAssertFalse(settings.hasCompletedOnboarding)
        controller.trialStateForTesting.submit("Pokaż komendy")
        try await settle(window)
        try await pressReturn()
        XCTAssertEqual(finished, 0, "Return never finishes even after the trial command succeeds")
        XCTAssertFalse(settings.hasCompletedOnboarding)

        // The second click of a double click on Next lands on Finish, which stands in its place; the 0.4 s settle window also guards accidental follow-up presses.
        func click(_ count: Int) -> NSEvent? {
            NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: count, pressure: 0)
        }
        pager.back()
        pager.next()
        XCTAssertFalse(pager.acceptsFinish(click(2)))
        XCTAssertFalse(pager.acceptsFinish(click(1)), "primary actions settle for 0.4 s right after changing step")
        clock += 0.45
        XCTAssertTrue(pager.acceptsFinish(click(1)))
        XCTAssertTrue(pager.acceptsFinish(nil))
        try await press("Zaczynamy", in: window)
        XCTAssertEqual(finished, 1)
    }

    func testComingBackLandsOnTheAIStepWithTheLookOneStepAway() async throws {
        let missing = Permissions()
        missing.states[.screenRecording] = .denied
        for permissions in [missing, Permissions()] {
            let settings = makeSettings()
            settings.activateAI(model: "sonnet")
            settings.markOnboardingCompleted()
            let controller = makeOnboarding(settings, permissions: permissions)
            let window = controller.windowForTesting
            defer { window.close() }
            try await settle(window)
            XCTAssertEqual(controller.pagerForTesting.page, .ai)
            XCTAssertEqual(controller.flowForTesting.isPermissionsOnlyReturn, permissions === missing)
            if permissions === missing {
                missing.states[.screenRecording] = .granted
                controller.refreshPermissionsForTesting()
                XCTAssertTrue(controller.flowForTesting.isPermissionsOnlyReturn)
                XCTAssertTrue(controller.flowForTesting.canStart)
            }
            try await press("Wstecz", in: window)
            XCTAssertEqual(controller.pagerForTesting.page, .presence)
        }
    }

    func testAModelTypedButNotUsedIsNotReplacedByTheOneBefore() {
        let settings = makeSettings()
        let controller = makeOnboarding(settings)
        defer { controller.windowForTesting.close() }
        let flow = controller.flowForTesting
        flow.selectProvider(ModelPreset.openai.id)
        flow.providerState.customModel = "my-model"
        XCTAssertFalse(flow.commitDraftAndActivateAI())
        XCTAssertEqual(flow.saveError, L10n.tr("onboarding.ai.model_not_used"))
        XCTAssertFalse(settings.isAIActivated)
        XCTAssertEqual(flow.providerState.customModel, "my-model")
    }

    func testATypedKeyAndTheQuestionAboutItSurviveTheOtherPages() async throws {
        let settings = makeSettings()
        let controller = makeOnboarding(settings)
        let window = controller.windowForTesting, pager = controller.pagerForTesting, flow = controller.flowForTesting
        defer { window.close() }
        pager.go(to: .ai)
        try await settle(window)
        flow.selectProvider(ModelPreset.openai.id)
        flow.providerState.keyDraft = "sk-unsaved-key"
        XCTAssertTrue(flow.hasUnsavedTypedAPIKey)

        pager.go(to: .climate)
        try await settle(window)
        XCTAssertTrue(flow.hasUnsavedTypedAPIKey)
        XCTAssertFalse(controller.requestClose(), "Esc on the first page asks too")
        XCTAssertEqual(flow.pendingDiscardAction, .closeWindow)
        flow.cancelDiscard()
        pager.go(to: .ai)
        try await settle(window)
        XCTAssertEqual(flow.providerState.keyDraft, "sk-unsaved-key")
        XCTAssertEqual(flow.selectedProviderTag, ModelPreset.openai.id)
        XCTAssertNil(flow.pendingDiscardAction)
    }

    func testChoicesAreSavedAtOnce() async throws {
        let defaults = makeDefaults()
        let settings = makeSettings(defaults)
        let controller = makeOnboarding(settings)
        let window = controller.windowForTesting
        defer { window.close() }
        try await settle(window)

        try await press("Aurora", in: window)
        XCTAssertEqual(settings.appearance.preset, .aurora)
        controller.pagerForTesting.next()
        try await settle(window)
        try await press("Klasyczny", in: window)
        XCTAssertFalse(settings.hybridBar)
        try await press("Kropla", in: window)
        XCTAssertEqual(settings.appearance.orb, .drop)
        try await press("Kulka pod notchem", in: window)
        XCTAssertFalse(settings.appearance.showsOrb)
        let shown = try await texts(in: window)
        XCTAssertFalse(shown.contains("Kropla"), "no orb, no orbs to choose from")

        let saved = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertEqual(saved.appearance, settings.appearance)
        XCTAssertFalse(saved.hybridBar)
        XCTAssertFalse(saved.hasCompletedOnboarding)
    }

    // MARK: Calm

    func testPollingRedrawsNothingUntilAPermissionChanges() async throws {
        let permissions = Permissions()
        permissions.states = [.screenRecording: .denied, .microphone: .notDetermined]
        let controller = makeOnboarding(makeSettings(), permissions: permissions)
        let window = controller.windowForTesting
        defer { window.close() }
        controller.pagerForTesting.go(to: .screen)
        try await settle(window, milliseconds: 500)

        let before = OnboardingRedraws.total
        for _ in 0..<5 {
            controller.refreshPermissionsForTesting()
            try await settle(window, milliseconds: 20)
        }
        XCTAssertEqual(OnboardingRedraws.total, before)

        permissions.states[.screenRecording] = .granted
        controller.refreshPermissionsForTesting()
        try await settle(window)
        XCTAssertGreaterThan(OnboardingRedraws.total, before)
    }

    func testNothingIsDrawnAtRestOnAnyPage() async throws {
        let controller = makeOnboarding(makeSettings())
        let window = controller.windowForTesting
        defer { window.close() }
        for page in OnboardingPage.allCases {
            controller.pagerForTesting.go(to: page)
            try await settle(window, milliseconds: 700)
            let before = OrbView.drawnFrames
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(OrbView.drawnFrames, before, "\(page)")
        }
    }

    // MARK: The window

    func testTheWindowKeepsItsTopEdgeAndStaysOnTheScreen() {
        let visible = NSRect(x: 0, y: 80, width: 1400, height: 800)
        let start = NSRect(x: 400, y: 300, width: 560, height: 500)
        let taller = OnboardingWindowController.frame(start, fitting: 640.2, in: visible)
        XCTAssertEqual(taller, NSRect(x: 400, y: 159, width: 560, height: 641))
        let shorter = OnboardingWindowController.frame(start, fitting: 400, in: visible)
        XCTAssertEqual(shorter.maxY, start.maxY)
        let low = OnboardingWindowController.frame(start, fitting: 780, in: visible)
        XCTAssertEqual(low.minY, visible.minY)
        XCTAssertEqual(OnboardingWindowController.frame(start, fitting: 2000, in: visible).height, visible.height)
    }

    func testTheWindowTakesEachPagesHeight() async throws {
        let controller = makeOnboarding(makeSettings())
        let window = controller.windowForTesting, pager = controller.pagerForTesting
        defer { window.close() }
        for page in OnboardingPage.allCases {
            pager.go(to: page)
            window.contentView?.layoutSubtreeIfNeeded()
            try await eventually { pager.heights[page] != nil }
            let height = try XCTUnwrap(pager.heights[page])
            // The screen of a CI machine is lower than some pages.
            let whole = ceil(height) + OnboardingFooterBar.height
            let room = try XCTUnwrap(window.screen ?? NSScreen.main).visibleFrame.height
            try await eventually { abs(window.frame.height - min(whole, room)) <= 1 && pager.overflows == (whole > room) }
            XCTAssertEqual(window.frame.height, min(whole, room), accuracy: 1, "\(page)")
            XCTAssertEqual(pager.overflows, whole > room, "\(page)")
            XCTAssertEqual(window.frame.width, 560)
        }
    }

    /// On screen, though transparent: one glide per change, from wherever the window is, with the top edge in place.
    func testTheWindowGlidesWithThePagesAndCanBeInterrupted() async throws {
        let controller = makeOnboarding(makeSettings())
        let window = controller.windowForTesting, pager = controller.pagerForTesting
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNotNil(pager.heights[.climate], "known before the window is shown")
        try await settle(window)
        let visible = try XCTUnwrap(window.screen ?? NSScreen.main).visibleFrame
        window.setFrameTopLeftPoint(NSPoint(x: visible.minX, y: visible.maxY))
        window.orderFrontRegardless()
        try XCTSkipIf(!window.isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let top = window.frame.maxY
        let tall = min(ceil(try XCTUnwrap(pager.heights[.presence])) + OnboardingFooterBar.height, visible.height)
        // Leave a measurable travel distance even when the screen clips both pages.
        if tall - window.frame.height < 50 {
            pager.measured(tall - OnboardingFooterBar.height - 100, of: .climate)
            try await eventually { abs(window.frame.height - (tall - 100)) <= 1 }
        }
        let short = window.frame.height
        XCTAssertGreaterThan(tall, short)

        func sample(until done: (CGFloat) -> Bool) async throws -> [CGFloat] {
            var heights: [CGFloat] = []
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                try await Task.sleep(for: .milliseconds(8))
                heights.append(window.frame.height)
                XCTAssertEqual(window.frame.maxY, top, accuracy: 1)
            } while !done(window.frame.height) && ContinuousClock.now < deadline
            return heights
        }

        pager.next()
        let growing = try await sample { abs($0 - tall) <= 1 }
        XCTAssertEqual(growing, growing.sorted(), "never back and forth")
        let distinct = Set(growing.map { $0.rounded() })
        XCTAssertGreaterThan(distinct.count, max(1, min(5, growing.count / 5)), "a glide, not a jump: \(growing)")
        XCTAssertEqual(try XCTUnwrap(growing.last), tall, accuracy: 1)

        pager.back()
        let turned = try await sample { $0 < tall - 1 }
        let middle = try XCTUnwrap(turned.last)
        XCTAssertTrue(middle > short && middle < tall, "\(turned)")
        pager.next()
        let again = try await sample { abs($0 - tall) <= 1 }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(again.min()), short + 1, "turns round where it is")
        XCTAssertEqual(try XCTUnwrap(again.last), tall, accuracy: 1)
    }

    func testAPageTallerThanTheScreenScrolls() async throws {
        let controller = makeOnboarding(makeSettings())
        let window = controller.windowForTesting, pager = controller.pagerForTesting
        defer { window.close() }
        try await settle(window)
        let screen = try XCTUnwrap((window.screen ?? NSScreen.main)?.visibleFrame.height)
        pager.measured(screen + 200, of: .climate)
        XCTAssertTrue(pager.overflows)
        try await eventually { abs(window.frame.height - screen) <= 1 }
        XCTAssertEqual(window.frame.height, screen, accuracy: 1)
        // Hidden and shown again, or on another display: still reachable.
        pager.overflows = false
        controller.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification))
        XCTAssertTrue(pager.overflows)
        pager.measured(screen / 2, of: .climate)
        XCTAssertFalse(pager.overflows)
    }

    // MARK: The picker

    func testThePickerChangesBothSettingsAndLeadsToTheOrbsLook() async throws {
        let settings = makeSettings()
        var opened = 0
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 420), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ScreenPresencePicker(settings: settings, onOpenAppearance: { opened += 1 }))
        defer { window.close() }
        try await settle(window)
        try await press("Klasyczny", in: window)
        XCTAssertFalse(settings.hybridBar)
        try await press("Hybrydowy", in: window)
        XCTAssertTrue(settings.hybridBar)
        try await press("Kulka pod notchem", in: window)
        XCTAssertFalse(settings.appearance.showsOrb)
        try await press("Kulka pod notchem", in: window)
        XCTAssertTrue(settings.appearance.showsOrb)
        try await press("Wygląd kulki…", in: window)
        XCTAssertEqual(opened, 1)

        // Turned on, it greets for about a second and rests.
        try await Task.sleep(for: .seconds(4))
        let before = OrbView.drawnFrames
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(OrbView.drawnFrames, before)
    }

    func testThePreviewPlacesTheOrbAndTheBarLikeTheScreen() {
        typealias Layout = ScreenPresencePreview.Layout
        for width in [360.0, 504, 700] {
            for orbSize in [AppearanceStyle.orbSizes.lowerBound, 44, AppearanceStyle.orbSizes.upperBound] {
                for hybrid in [false, true] {
                    let size = CGSize(width: width, height: ScreenPresencePreview.height)
                    let on = Layout(size: size, orbSize: orbSize, showsOrb: true, hybrid: hybrid)
                    let off = Layout(size: size, orbSize: orbSize, showsOrb: false, hybrid: hybrid)
                    XCTAssertEqual(on.scale, off.scale, "turning the orb on never zooms the desktop")
                    let menuBar = Layout.menuBar * on.scale, stage = CGRect(origin: .zero, size: size)
                    XCTAssertEqual(on.orb.minY, menuBar + OrbPlacement.edge * on.scale, accuracy: 0.01)
                    XCTAssertEqual(on.orb.midX, size.width / 2, accuracy: 0.01)
                    XCTAssertEqual(off.bar.minY, menuBar + CommandBarAnchor.topInset * on.scale, accuracy: 0.01)
                    XCTAssertGreaterThan(on.bar.minY, on.orb.maxY)
                    for rect in [on.bar, off.bar, on.orb] { XCTAssertTrue(stage.contains(rect), "\(rect)") }
                }
            }
        }
    }

    func testSettingsLeadFromBehaviorToTheOrbsLook() async throws {
        APIKeyStore.shared.usesKeychain = false
        let settings = makeSettings()
        let controller = SettingsWindowController(settings: settings, claudeStatus: { ClaudeStatus() }, permissions: Permissions(), autosavesFrame: false)
        defer { controller.forceCloseForTesting() }
        let window = controller.windowForTesting
        window.alphaValue = 0
        controller.selectSection(.behavior)
        try await settle(window)
        try await press("Wygląd kulki…", in: window)
        XCTAssertEqual(controller.selectedSection, .appearance)
    }

    func testClosingYieldsToPreviousAppOnlyWhenNotFinishing() {
        let settings = makeSettings()
        var yields = 0
        var finished = 0

        // Normal close yields focus back to the previous app.
        let dismissed = makeOnboarding(settings, yieldToPreviousApp: { yields += 1 })
        dismissed.windowForTesting.close()
        XCTAssertEqual(yields, 1, "closing onboarding without finishing yields focus")

        // Completing onboarding opens the bar with keyboard focus, so it must not yield.
        let completed = makeOnboarding(settings, yieldToPreviousApp: { yields += 1 })
        completed.onFinish = { finished += 1 }
        completed.flowForTesting.onFinish?()
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(yields, 1, "finishing onboarding must not yield focus away from the bar")
        XCTAssertTrue(settings.hasCompletedOnboarding)
    }

    // MARK: Pictures

    /// Pictures for a visual check in `HG_ONB_RENDERS`; skipped without it.
    func testRendersAllPagesAndTheBehaviorSection() async throws {
        guard let path = ProcessInfo.processInfo.environment["HG_ONB_RENDERS"], !path.isEmpty else { throw XCTSkip("manual onboarding previews") }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func save(_ window: NSWindow, _ name: String) { XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("\(name).png")).hasPrefix("window ")) }

        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            let settings = makeSettings(language: language)
            let permissions = Permissions()
            permissions.states = [.screenRecording: .granted, .accessibility: .denied, .microphone: .notDetermined, .speechRecognition: .notDetermined]
            let controller = makeOnboarding(settings, permissions: permissions,
                                            claude: ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai"))
            let window = controller.windowForTesting, pager = controller.pagerForTesting
            defer { window.close() }
            try await settle(window, milliseconds: 700)
            save(window, "1-klimat-\(code)")
            if code == "en" { settings.appearance.apply(.aurora) }
            pager.next()
            try await settle(window, milliseconds: 700)
            save(window, "2-ekran-\(code)")
            settings.appearance.showsOrb = false
            settings.hybridBar = false
            try await settle(window, milliseconds: 900)
            save(window, "2-ekran-bez-kulki-\(code)")
            settings.appearance.showsOrb = true
            pager.next()
            try await settle(window, milliseconds: 900)
            save(window, "3-start-\(code)")
            controller.flowForTesting.selectProvider(ModelPreset.openai.id)
            try await settle(window, milliseconds: 500)
            save(window, "3-start-openai-\(code)")
            controller.flowForTesting.selectProvider(AppSettings.claudeProviderID)
            permissions.states = [:]
            controller.refreshPermissionsForTesting()
            try await settle(window, milliseconds: 900)
            save(window, "3-start-gotowe-\(code)")

            for width in [640.0, 860] {
                APIKeyStore.shared.usesKeychain = false
                let controller = SettingsWindowController(settings: settings, claudeStatus: { ClaudeStatus() }, permissions: Permissions(), autosavesFrame: false)
                defer { controller.forceCloseForTesting() }
                let window = controller.windowForTesting
                window.alphaValue = 0
                window.setContentSize(NSSize(width: width, height: 960))
                controller.selectSection(.behavior)
                for (shows, hybrid) in [(true, true), (false, false)] {
                    settings.appearance.showsOrb = shows
                    settings.hybridBar = hybrid
                    try await settle(window, milliseconds: 900)
                    save(window, "zachowanie-\(Int(width))-\(shows ? "kulka" : "pasek")-\(code)")
                }
            }
        }
    }
}
