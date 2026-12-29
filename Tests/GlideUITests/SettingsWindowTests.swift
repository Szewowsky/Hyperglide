import AppKit
import os
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
private final class MockSettingsPermissions: PermissionsProviding {
    var states: [PermissionKind: PermissionState] = [
        .screenRecording: .granted,
        .accessibility: .granted,
        .microphone: .granted,
        .speechRecognition: .notDetermined,
    ]

    func state(_ kind: PermissionKind) -> PermissionState {
        states[kind] ?? .notDetermined
    }

    func request(_ kind: PermissionKind) async -> PermissionState {
        state(kind)
    }

    func openSystemSettings(_ kind: PermissionKind) {}
}

@MainActor
private final class MockSettingsRegistrar: HotKeyRegistrar {
    final class Registration: HotKeyRegistration {
        func unregister() {}
    }

    func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                  onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? {
        Registration()
    }
}

@MainActor
final class SettingsWindowTests: XCTestCase {
    private var suites: [String] = []
    private var tempDirs: [URL] = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        AppLocalization.shared.resetToSystem()
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.settings-win-\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-settings-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    /// Renders every section in the forced dark theme at the minimum, compact, default, and large sizes.
    /// The PNGs stay in `/private/tmp/hyperglide-settings-renders` for a visual check
    /// (`hyperglide-<width>x<height>-<section>.png`); nothing touches real preferences or shows on screen.
    func testControllerRendersAllSectionsDarkAtSmallAndLargeSizesOffscreen() throws {
        APIKeyStore.shared.usesKeychain = false
        let settings = AppSettings(defaults: makeDefaults())
        settings.model = "sonnet"
        settings.voiceLocale = "pl-PL"
        settings.voiceCommitPause = 1.5
        settings.maxStepsPerTask = 80
        settings.astraClipConsent = false
        settings.voiceAccuracy = .parakeetV3
        settings.saveAlias(CommandAlias(phrase: "Myśl mocniej", targetID: "effort"))

        let center = ShortcutCenter(settings: settings, registrar: MockSettingsRegistrar())
        center.astraClipWanted = { settings.holdsAstraClipShortcut }
        center.refresh()

        let controller = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "1.0.0", loggedIn: true, authMethod: "claude.ai") },
            permissions: MockSettingsPermissions(),
            shortcuts: center,
            autosavesFrame: false
        )

        let mirrorWindow = Mirror(reflecting: controller).children.first { $0.label == "window" }?.value as? UIEditableWindow
        let window: NSWindow = try XCTUnwrap(mirrorWindow)
        window.alphaValue = 0
        window.ignoresMouseEvents = true

        // Theme and brand are fixed by the controller, not by the system appearance.
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        XCTAssertEqual(window.title, "Hyperglide")
        XCTAssertEqual(window.contentMinSize, SettingsWindowController.minimumContentSize)
        XCTAssertGreaterThanOrEqual(SettingsWindowController.minimumContentSize.width, 640)
        XCTAssertGreaterThanOrEqual(SettingsWindowController.minimumContentSize.height, 500)

        let sizes = [
            SettingsWindowController.minimumContentSize,
            NSSize(width: 720, height: 560),
            SettingsWindowController.defaultContentSize,
            NSSize(width: 1120, height: 780),
        ]

        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? "/private/tmp/hyperglide-settings-renders", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for size in sizes {
            window.setContentSize(size)
            for section in SettingsSection.allCases {
                controller.selectSection(section)
                XCTAssertEqual(controller.selectedSection, section)
                window.contentView?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                let url = dir.appendingPathComponent("hyperglide-\(Int(size.width))x\(Int(size.height))-\(section.rawValue).png")
                let report = controller.debugSnapshot(to: url)
                XCTAssertTrue(report.hasPrefix("window "), "Unexpected snapshot result: \(report)")
                let data = try Data(contentsOf: url)
                XCTAssertGreaterThan(data.count, 1_000, "Rendered PNG should not be empty for \(section)")
                let image = try XCTUnwrap(NSBitmapImageRep(data: data))
                // Top-left corner is the sidebar: graphite, never a light system background.
                let corner = try XCTUnwrap(image.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
                XCTAssertLessThan(corner.brightnessComponent, 0.2, "Sidebar must render dark for \(section) at \(size)")
            }
        }
    }

    func testSmallSavedWindowIsEnlargedToTheMinimum() throws {
        APIKeyStore.shared.usesKeychain = false
        let settings = AppSettings(defaults: makeDefaults())
        let controller = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: MockSettingsPermissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: MockSettingsRegistrar()),
            autosavesFrame: false
        )
        let mirrorWindow = Mirror(reflecting: controller).children.first { $0.label == "window" }?.value as? UIEditableWindow
        let window: NSWindow = try XCTUnwrap(mirrorWindow)
        XCTAssertNotEqual(window.sharingType, .none, "without connections there is no private folder to show, so recordings keep the window")
        window.alphaValue = 0

        // A frame autosaved by the old 460×420 window.
        window.contentMinSize = NSSize(width: 100, height: 100)
        window.setContentSize(NSSize(width: 460, height: 420))
        window.contentMinSize = SettingsWindowController.minimumContentSize
        controller.enforceMinimumSize()
        let content = window.contentRect(forFrameRect: window.frame).size
        XCTAssertGreaterThanOrEqual(content.width, SettingsWindowController.minimumContentSize.width)
        XCTAssertGreaterThanOrEqual(content.height, SettingsWindowController.minimumContentSize.height)

        // A window already big enough keeps its size.
        window.setContentSize(NSSize(width: 1000, height: 700))
        controller.enforceMinimumSize()
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 1000, height: 700))
    }

    func testControllerSectionSwitchAndCloseCancelShortcutRecording() throws {
        APIKeyStore.shared.usesKeychain = false
        let settings = AppSettings(defaults: makeDefaults())
        let center = ShortcutCenter(settings: settings, registrar: MockSettingsRegistrar())
        center.refresh()

        let controller = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: MockSettingsPermissions(),
            shortcuts: center,
            autosavesFrame: false
        )
        let mirrorWindow = Mirror(reflecting: controller).children.first { $0.label == "window" }?.value as? UIEditableWindow
        let window: NSWindow = try XCTUnwrap(mirrorWindow)

        controller.selectSection(.shortcuts)
        center.recorder.start(role: .glide, window: window)
        XCTAssertTrue(center.isRecording)

        controller.selectSection(.ai)
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertEqual(center.registered[.glide], settings.hotKey)

        // Closing the window while recording also cancels recording cleanly.
        controller.selectSection(.shortcuts)
        center.recorder.start(role: .astraClip, window: window)
        XCTAssertTrue(center.isRecording)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
    }

    func testAstraSectionAllowsSwitchingFromSonnetToAstraModel() {
        APIKeyStore.shared.usesKeychain = false
        let settings = AppSettings(defaults: makeDefaults())
        settings.model = "sonnet"
        settings.astraClipConsent = true

        let center = ShortcutCenter(settings: settings, registrar: MockSettingsRegistrar())
        center.astraClipWanted = { settings.holdsAstraClipShortcut }
        center.refresh()

        let before = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(before.tone, .needsSwitchToAstra)
        XCTAssertEqual(before.quickAction, .switchToAstra)

        settings.model = AppSettings.astraClipModelID
        center.refresh()
        let after = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: center)
        XCTAssertEqual(after.tone, .ready)
    }

    func testEffortOptionsAndFormattingCoverClaudeCodexAndAPIProviders() {
        APIKeyStore.shared.usesKeychain = false
        let settings = AppSettings(defaults: makeDefaults(), preferredLanguages: ["en-US"])

        settings.model = "sonnet"
        XCTAssertEqual(settings.effortOptions, ["low", "medium", "high"])
        settings.selectedEffort = "high"
        XCTAssertEqual(settings.selectedEffort, "high")

        settings.model = AppSettings.astraClipModelID
        XCTAssertTrue(settings.effortOptions.contains("xhigh"))
        XCTAssertTrue(settings.effortOptions.contains("persistent"))
        settings.selectedEffort = "xhigh"
        XCTAssertEqual(settings.selectedEffort, "xhigh")
        XCTAssertEqual(SettingsAISectionView.effortLabel("xhigh"), "Extra high")
        XCTAssertEqual(SettingsAISectionView.effortLabel("medium"), "Medium")

        settings.model = "openai/gpt-5.4"
        XCTAssertEqual(settings.effortOptions, [])
        XCTAssertEqual(settings.selectedEffort, "")
    }

    func testSidebarFooterPreservesStatusActionsEscAndVoiceOverInNormalAndCompactLayouts() async throws {
        APIKeyStore.shared.usesKeychain = false
        let cases: [(lang: InterfaceLanguage, licenses: String, autosave: String, done: String)] = [
            (.polish, "Licencje", "Autozapis", "Gotowe"),
            (.english, "Licenses", "Autosave", "Done"),
        ]

        for testCase in cases {
            for compact in [false, true] {
                let settings = AppSettings(defaults: makeDefaults(), preferredLanguages: ["en-US"])
                settings.interfaceLanguage = testCase.lang
                let navigation = SettingsNavigationModel(initialSection: .behavior)
                let permissions = UIPermissionMonitor(permissions: MockSettingsPermissions())
                let shortcuts = ShortcutCenter(settings: settings, registrar: MockSettingsRegistrar())

                var licensesCount = 0
                var doneCount = 0
                let sidebar = SettingsSidebarView(
                    navigation: navigation,
                    settings: settings,
                    permissions: permissions,
                    shortcuts: shortcuts,
                    compact: compact,
                    onLicenses: { licensesCount += 1 },
                    onDone: { doneCount += 1 }
                )
                .environment(\.colorScheme, .dark)

                let width = SettingsSidebarView.width(compact: compact)
                let host = NSHostingView(rootView: sidebar)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: width, height: 520),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.contentView = host
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                defer {
                    window.close()
                    AccessibleTexts.enable(false)
                }

                host.frame = NSRect(x: 0, y: 0, width: width, height: 520)
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1,
                                         "Sidebar overflowed at compact=\(compact) lang=\(testCase.lang)")

                AccessibleTexts.enable(true)
                _ = AccessibleTexts.all(in: window)
                try await Task.sleep(for: .milliseconds(60))

                let texts = AccessibleTexts.all(in: window)
                XCTAssertTrue(texts.contains(testCase.licenses),
                              "Missing licenses label '\(testCase.licenses)' for compact=\(compact): \(texts)")
                XCTAssertTrue(texts.contains(testCase.autosave),
                              "Missing autosave status '\(testCase.autosave)' for compact=\(compact): \(texts)")
                XCTAssertTrue(texts.contains(testCase.done),
                              "Missing done label '\(testCase.done)' for compact=\(compact): \(texts)")

                let licensesButtons = findAccessibilityButtons(titled: testCase.licenses, in: window)
                XCTAssertEqual(licensesButtons.count, 1,
                               "Expected one licenses button for compact=\(compact) lang=\(testCase.lang)")
                _ = licensesButtons.first?.perform(NSSelectorFromString("accessibilityPerformPress"))
                XCTAssertEqual(licensesCount, 1)

                let doneButtons = findAccessibilityButtons(titled: testCase.done, in: window)
                XCTAssertEqual(doneButtons.count, 1,
                               "Expected one done button for compact=\(compact) lang=\(testCase.lang)")
                _ = doneButtons.first?.perform(NSSelectorFromString("accessibilityPerformPress"))
                XCTAssertEqual(doneCount, 1)

                let escEvent = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}",
                    isARepeat: false,
                    keyCode: 53
                ))
                XCTAssertTrue(window.performKeyEquivalent(with: escEvent),
                              "Esc should trigger Done shortcut at compact=\(compact) lang=\(testCase.lang)")
                XCTAssertEqual(doneCount, 2,
                               "Esc should invoke onDone exactly once at compact=\(compact) lang=\(testCase.lang)")
            }
        }
    }

    /// 05: in a provider's details the sidebar footer says "Manual save", "Unsaved changes" after an edit, and
    /// never "Autosave"; outside the details "Autosave" is back. Real controller and window, isolated settings,
    /// in-memory keys, a local provider with stubbed test and list. The footer is read from the sidebar column
    /// only: the details body repeats the manual-save words, so a wrong footer can't pass on that copy.
    func testSidebarFooterShowsManualSaveOnlyInProviderDetails() async throws {
        APIKeyStore.shared.usesKeychain = false
        let cases: [(lang: InterfaceLanguage, auto: String, manual: String, unsaved: String, done: String)] = [
            (.polish, "Autozapis", "Zapis ręczny", "Niezapisane zmiany", "Gotowe"),
            (.english, "Autosave", "Manual save", "Unsaved changes", "Done"),
        ]
        for c in cases {
            for (compact, size) in [(false, SettingsWindowController.defaultContentSize), (true, NSSize(width: 700, height: 600))] {
                XCTAssertEqual(size.width < SettingsView.compactWidth, compact)
                let place = "lang=\(c.lang) compact=\(compact)"
                let settings = AppSettings(defaults: makeDefaults(), preferredLanguages: ["en-US"])
                settings.interfaceLanguage = c.lang
                settings.activateAI(model: "sonnet")
                settings.setRememberedModel("llama3", for: "ollama")
                let keys = APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] },
                                       address: { [weak settings] in settings?.keyAddress(for: $0) })
                let calls = OSAllocatedUnfairLock(initialState: 0)
                let providerState = UIProviderSetupState(
                    testConnection: { _ in
                        calls.withLock { $0 += 1 }
                        return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "stub")
                    },
                    listProviderModels: { _, _ in
                        calls.withLock { $0 += 1 }
                        return ["llama3"]
                    }
                )
                let controller = SettingsWindowController(
                    settings: settings,
                    claudeStatus: { ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "1.0.0", loggedIn: true) },
                    permissions: MockSettingsPermissions(),
                    shortcuts: ShortcutCenter(settings: settings, registrar: MockSettingsRegistrar()),
                    keys: keys,
                    codexStatusProvider: { nil },
                    makeProviderState: { providerState },
                    autosavesFrame: false
                )
                let window = controller.windowForTesting
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.setContentSize(size)
                defer {
                    controller.forceCloseForTesting()
                    AccessibleTexts.enable(false)
                    AppLocalization.shared.resetToSystem()
                }
                AccessibleTexts.enable(true)

                func expectFooter(_ expected: String, _ step: String, line: UInt = #line) async throws {
                    let (all, footer) = try await settledTexts(in: window,
                                                               sidebarWidth: SettingsSidebarView.width(compact: compact))
                    let where_ = "\(place) \(step): footer=\(footer)"
                    XCTAssertTrue(footer.contains(c.done), "sidebar column not found, \(where_)", line: line)
                    XCTAssertTrue(footer.contains(expected), "expected '\(expected)', \(where_)", line: line)
                    for other in [c.auto, c.manual, c.unsaved] where other != expected {
                        XCTAssertFalse(footer.contains(other), "unexpected '\(other)', \(where_)", line: line)
                    }
                    if expected != c.auto {
                        XCTAssertFalse(all.contains(c.auto), "'\(c.auto)' in provider details, \(place) \(step)", line: line)
                    }
                }

                // AI hub, no provider open: the general status.
                XCTAssertNil(controller.inspectedAIProviderID)
                try await expectFooter(c.auto, "hub")

                controller.navigateToAI(.provider("ollama"))
                XCTAssertEqual(controller.inspectedAIProviderID, "ollama")
                XCTAssertFalse(controller.hasUnsavedAIDraft)
                try await expectFooter(c.manual, "clean details")

                controller.aiCenterForTesting.providerState.customModel = "qwen3.5-custom"
                XCTAssertTrue(controller.hasUnsavedAIDraft)
                try await expectFooter(c.unsaved, "edited details")

                // Leaving the details (discarding the edit) brings autosave back.
                controller.selectSection(.behavior)
                XCTAssertEqual(controller.pendingAIDiscardAction, .switchSection(.behavior))
                controller.aiCenterForTesting.confirmDiscard()
                XCTAssertEqual(controller.selectedSection, .behavior)
                try await expectFooter(c.auto, "behavior after discard")

                // Nothing saved, tested or listed.
                XCTAssertEqual(calls.withLock { $0 }, 0, place)
                XCTAssertEqual(settings.model, "sonnet", place)
                XCTAssertEqual(settings.lastModel(for: .ollama), "llama3", place)
                XCTAssertNil(settings.providerBaseURLs["ollama"], place)
            }
        }
    }

    /// Everything VoiceOver reads in the window, and the labels of the elements that lie in the sidebar column
    /// (left of `sidebarWidth`). Elements without a frame are skipped, so a broken lookup finds no footer at all.
    private func settledTexts(in window: NSWindow, sidebarWidth: CGFloat) async throws -> (all: [String], sidebar: [String]) {
        window.contentView?.layoutSubtreeIfNeeded()
        _ = AccessibleTexts.all(in: window) // The first read makes SwiftUI build the tree.
        try await Task.sleep(for: .milliseconds(80))
        window.contentView?.layoutSubtreeIfNeeded()
        _ = AccessibleTexts.all(in: window)
        try await Task.sleep(for: .milliseconds(40))

        guard let content = window.contentView else { return ([], []) }
        var sidebar: [String] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? {
                object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
            }
            if let screenFrame = (read("accessibilityFrame") as? NSValue)?.rectValue,
               screenFrame.width > 0, screenFrame.height > 0 {
                let frame = window.convertFromScreen(screenFrame)
                if frame.minX >= -1, frame.maxX <= sidebarWidth + 1 {
                    for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
                        let value = read(key)
                        if let text = value as? String ?? (value as? NSAttributedString)?.string, !text.isEmpty {
                            sidebar.append(text)
                        }
                    }
                }
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            if let view = object as? NSView { view.subviews.forEach(visit) }
        }
        visit(content)
        return (AccessibleTexts.all(in: window), sidebar)
    }

    private func findAccessibilityButtons(titled title: String, in window: NSWindow) -> [NSObject] {
        guard let content = window.contentView else { return [] }
        var seen = Set<ObjectIdentifier>()
        var matches: [NSObject] = []
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? {
                object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
            }
            let role = read("accessibilityRole") as? String
            let labels = ["accessibilityLabel", "accessibilityTitle"].compactMap { key -> String? in
                let value = read(key)
                return value as? String ?? (value as? NSAttributedString)?.string
            }
            if role == "AXButton", labels.contains(title) {
                matches.append(object)
            }
            if let children = read("accessibilityChildren") as? [Any] {
                for case let child as NSObject in children {
                    visit(child)
                }
            }
            if let view = object as? NSView {
                for subview in view.subviews {
                    visit(subview)
                }
            }
        }
        visit(content)
        return matches
    }

    func testPermissionsSidebarShowsNoAccessLabelAndAccessibilityValueInNormalAndCompact() async throws {
        APIKeyStore.shared.usesKeychain = false
        let cases: [(lang: InterfaceLanguage, permissions: String, noAccess: String)] = [
            (.polish, "Uprawnienia", "Brak dostępu"),
            (.english, "Permissions", "No access"),
        ]
        for c in cases {
            for compact in [false, true] {
                let settings = AppSettings(defaults: makeDefaults(), preferredLanguages: ["en-US"])
                settings.interfaceLanguage = c.lang
                let navigation = SettingsNavigationModel(initialSection: .astraClips)
                let mockPerms = MockSettingsPermissions()
                mockPerms.states[.accessibility] = .denied
                let permissions = UIPermissionMonitor(permissions: mockPerms)
                let shortcuts = ShortcutCenter(settings: settings, registrar: MockSettingsRegistrar())

                let sidebar = SettingsSidebarView(
                    navigation: navigation,
                    settings: settings,
                    permissions: permissions,
                    shortcuts: shortcuts,
                    compact: compact
                )
                .environment(\.colorScheme, .dark)

                let width = SettingsSidebarView.width(compact: compact)
                let host = NSHostingView(rootView: sidebar)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: width, height: 520),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.contentView = host
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                defer {
                    window.close()
                    AccessibleTexts.enable(false)
                }

                host.frame = NSRect(x: 0, y: 0, width: width, height: 520)
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1,
                                         "Sidebar overflowed at compact=\(compact) lang=\(c.lang)")

                AccessibleTexts.enable(true)
                let (_, sidebarTexts) = try await settledTexts(in: window, sidebarWidth: width)
                XCTAssertTrue(sidebarTexts.contains(c.permissions), "Missing '\(c.permissions)' in \(sidebarTexts)")
                XCTAssertTrue(sidebarTexts.contains(c.noAccess), "Missing '\(c.noAccess)' for VoiceOver in \(sidebarTexts)")

                let permButtons = findAccessibilityButtons(titled: c.permissions, in: window)
                XCTAssertEqual(permButtons.count, 1)
                let axValue = permButtons.first?.value(forKey: "accessibilityValue") as? String
                XCTAssertEqual(axValue, c.noAccess, "VoiceOver value must include '\(c.noAccess)'")
            }
        }
    }
}
