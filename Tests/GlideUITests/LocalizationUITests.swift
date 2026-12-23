import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

@MainActor
final class LocalizationUITests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        L10n.setSelection(.system)
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.hyperglide.tests.localization.\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    func testInterfaceLanguagePersistsAndLeavesSpeechCommandsAndPromptsUntouched() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL", "en-US"])
        XCTAssertEqual(settings.interfaceLanguage, .system)
        XCTAssertEqual(settings.resolvedInterfaceLanguage, .polish)
        XCTAssertEqual(L10n.currentLanguage, .polish)

        settings.voiceLocale = "de-DE"
        settings.model = "codex/gpt-6.3-astra"
        settings.selectedEffort = "high"
        settings.interfaceLanguage = .english

        XCTAssertEqual(L10n.currentLanguage, .english)
        XCTAssertEqual(settings.voiceLocale, "de-DE", "speech recognition locale stays independent")
        XCTAssertEqual(settings.speechLocale.identifier, Locale(identifier: "de-DE").identifier)
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra")
        XCTAssertEqual(settings.selectedEffort, "high")

        // Persisted across re-init even under Polish OS preference.
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(reloaded.interfaceLanguage, .english)
        XCTAssertEqual(reloaded.resolvedInterfaceLanguage, .english)
        XCTAssertEqual(L10n.currentLanguage, .english)

        // Polish voice commands, Astra prompt, and Codex media prompt are invariant.
        XCTAssertEqual(LocalCommand.recognize("Przełącz na Astrę"), .glide(.selectModel("codex/gpt-6.3-astra")))
        XCTAssertEqual(LocalCommand.recognize("Ustaw poziom rozumowania na wysoki"), .glide(.effort("high")))
        XCTAssertTrue(AstraClipPolicy.prompt.contains("Opisz po polsku"))

        // Corrupt stored value safely falls back to .system.
        defaults.set("fr", forKey: "interfaceLanguage")
        let fallback = AppSettings(defaults: defaults, preferredLanguages: ["de-DE"])
        XCTAssertEqual(fallback.interfaceLanguage, .system)
        XCTAssertEqual(fallback.resolvedInterfaceLanguage, .english)
    }

    func testReasoningEffortLabelsStayEnglishWhileFieldLabelsAndDetailsLocalize() {
        for lang in [InterfaceLanguage.english, .polish] {
            let defaults = makeDefaults()
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            XCTAssertEqual(ReasoningEffortLevel.label("low"), "Low")
            XCTAssertEqual(ReasoningEffortLevel.label("medium"), "Medium")
            XCTAssertEqual(ReasoningEffortLevel.label("high"), "High")
            XCTAssertEqual(ReasoningEffortLevel.label("xhigh"), "Extra high")
            XCTAssertEqual(ReasoningEffortLevel.label("max"), "Max")
            XCTAssertEqual(ReasoningEffortLevel.label("ultra"), "Ultra")
            XCTAssertEqual(ReasoningEffortLevel.label("persistent"), "Persistent")
        }

        let enDetail = L10n.withLanguage(.english) { ReasoningEffortLevel.detail("high") }
        let plDetail = L10n.withLanguage(.polish) { ReasoningEffortLevel.detail("high") }
        XCTAssertNotEqual(enDetail, plDetail)
        XCTAssertNotEqual(L10n.tr("settings.ai.effort", language: .english),
                          L10n.tr("settings.ai.effort", language: .polish))
    }

    func testStatusMenuUpdatesLiveWithoutRestart() throws {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let mode = GlideStudioMode(defaults: defaults)
        let status = StatusItemController(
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
        addTeardownBlock { status.removeStatusItemForTesting() }

        let menu = try XCTUnwrap(status.menuForTesting)
        XCTAssertTrue(menu.items.contains { $0.title.hasPrefix("Open Hyperglide") && $0.title.contains("⌥Space") })
        XCTAssertTrue(menu.items.contains { $0.title == "Settings…" })
        XCTAssertTrue(menu.items.contains { $0.title == "Quit Hyperglide" })

        settings.interfaceLanguage = .polish
        XCTAssertTrue(menu.items.contains { $0.title.hasPrefix("Otwórz Hyperglide") && $0.title.contains("⌥Space") })
        XCTAssertTrue(menu.items.contains { $0.title == "Ustawienia…" })
        XCTAssertTrue(menu.items.contains { $0.title == "Zakończ Hyperglide" })

        settings.interfaceLanguage = .english
        XCTAssertTrue(menu.items.contains { $0.title.hasPrefix("Open Hyperglide") && $0.title.contains("⌥Space") })
    }

    func testHybridCommandBarDiscAndSettingsRenderCleanlyInPolishAndEnglish() async throws {
        let previewRoot = ProcessInfo.processInfo.environment["HYPERGLIDE_SAVE_LOC_PREVIEWS"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let previewRoot {
            try FileManager.default.createDirectory(at: previewRoot, withIntermediateDirectories: true)
        }

        let keys = APIKeyStore.shared
        let previousKeychainSetting = keys.usesKeychain
        keys.usesKeychain = false
        defer { keys.usesKeychain = previousKeychainSetting }
        let claude = UIClaudeStatusModel(fetch: {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
        })
        let audioDevices = AudioInputDeviceCatalog()
        let loginItem = LoginItemController(service: InertLoginItemService())

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let defaults = makeDefaults()
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.hybridBar = true
            settings.model = "codex/gpt-6.3-astra"
            settings.selectedEffort = "xhigh"
            let shortcuts = ShortcutCenter(settings: settings, registrar: FakeRegistrar())
            let permissions = UIPermissionMonitor(permissions: SyntheticPermissions())

            // Render every Settings tab across PL and EN on synthetic data (default and compact widths).
            for section in SettingsSection.allCases {
                let nav = SettingsNavigationModel(initialSection: section)
                let view = SettingsView(
                    settings: settings,
                    permissions: permissions,
                    claude: claude,
                    audioDevices: audioDevices,
                    shortcuts: shortcuts,
                    loginItem: loginItem,
                    navigation: nav
                )
                .environment(\.colorScheme, .dark)

                let host = NSHostingView(rootView: view)
                let size = NSSize(width: SettingsWindowController.defaultContentSize.width,
                                  height: SettingsWindowController.defaultContentSize.height)
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()

                let rep: NSBitmapImageRep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                XCTAssertGreaterThanOrEqual(rep.pixelsWide, Int(size.width))
                XCTAssertGreaterThanOrEqual(rep.pixelsHigh, Int(size.height))

                if let previewRoot {
                    let png: Data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    let file = previewRoot.appendingPathComponent("settings-\(section.rawValue)-\(code).png")
                    try png.write(to: file)
                }
            }

            // Compact width check for key Settings tabs (Behavior & AI) to verify no clipping at 700pt.
            for section in [SettingsSection.behavior, .ai] {
                let nav = SettingsNavigationModel(initialSection: section)
                let view = SettingsView(
                    settings: settings,
                    permissions: permissions,
                    claude: claude,
                    audioDevices: audioDevices,
                    shortcuts: shortcuts,
                    loginItem: loginItem,
                    navigation: nav
                )
                .environment(\.colorScheme, .dark)
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(origin: .zero, size: NSSize(width: 700, height: 560))
                host.layoutSubtreeIfNeeded()
                let rep: NSBitmapImageRep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                XCTAssertGreaterThanOrEqual(rep.pixelsWide, 700)

                if let previewRoot {
                    let png: Data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    let file = previewRoot.appendingPathComponent("settings-\(section.rawValue)-compact-\(code).png")
                    try png.write(to: file)
                }
            }

            // Verify CommandBarDisc compact ViewThatFits variants at narrow widths (icon+keycap+disc vs disc only).
            for width in [CGFloat(120), CGFloat(45)] {
                let disc = CommandBarDisc(
                    symbol: "mic",
                    size: 34,
                    title: L10n.tr("bar.hybrid.disc.start_a11y", language: lang.resolved()),
                    hint: L10n.format("bar.hybrid.disc.start_hint", language: lang.resolved(), "1.5"),
                    showsShortcut: true,
                    action: {}
                )
                .frame(width: width)
                .environment(\.colorScheme, .dark)
                let discHost = NSHostingView(rootView: disc)
                discHost.frame = NSRect(origin: .zero, size: NSSize(width: width, height: 42))
                discHost.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(discHost.fittingSize.width, width + 1)
            }

            // Render Hybrid CommandBarComposerToolbar (with CommandBarDisc icon + ⌘D + white mic + effort Extra high) and Classic.
            for isHybrid in [true, false] {
                let model = CommandPanelModel(modelID: "codex/gpt-6.3-astra")
                model.hybridBar = isHybrid
                model.effort = "xhigh"
                model.effortOptions = ["low", "medium", "high", "xhigh", "max"]
                model.panelIsKey = true
                if isHybrid {
                    model.append(.user, code == "pl" ? "Otwórz ustawienia" : "Open settings")
                    model.append(.agent, code == "pl" ? "Gotowe — otworzyłem ustawienia." : "Done — settings opened.")
                }
                let pointer = CommandBarPointer()
                let toolbar = CommandBarComposerToolbar(model: model, voiceMeter: nil)
                    .frame(width: CommandBarSurface.expandedWidth)
                    .padding(10)
                    .background(Color(white: 0.10))
                    .environment(\.colorScheme, .dark)
                    .environmentObject(pointer)

                let host = NSHostingView(rootView: toolbar)
                let fitting = host.fittingSize
                XCTAssertGreaterThan(fitting.width, 300)
                XCTAssertGreaterThan(fitting.height, 36)
                host.frame = NSRect(origin: .zero, size: fitting)
                host.layoutSubtreeIfNeeded()

                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: fitting),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer {
                    window.close()
                    AccessibleTexts.enable(false)
                }

                AccessibleTexts.enable(true)
                _ = AccessibleTexts.all(in: window)
                try await Task.sleep(for: .milliseconds(50))

                let rep: NSBitmapImageRep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                XCTAssertGreaterThan(rep.pixelsWide, 300)

                if let previewRoot {
                    let png: Data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    let modeName = isHybrid ? "hybrid-composer" : "classic-composer"
                    try png.write(to: previewRoot.appendingPathComponent("\(modeName)-\(code).png"))
                }

                // Verify CommandBarDisc exposes localized label+shortcut without duplicating hidden icon text.
                let a11yLabels = AccessibleTexts.all(in: window)
                let expectedTalkA11y = L10n.tr("bar.hybrid.disc.start_a11y", language: lang.resolved())
                XCTAssertTrue(a11yLabels.contains(expectedTalkA11y),
                              "Missing talk accessibility label '\(expectedTalkA11y)' in \(a11yLabels)")
                XCTAssertTrue(a11yLabels.contains("Extra high"), "Reasoning effort value should stay Extra high in \(code): \(a11yLabels)")
            }
        }
    }
}

@MainActor
private final class SyntheticPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState {
        switch kind {
        case .screenRecording, .accessibility, .microphone: return .granted
        case .speechRecognition: return .notDetermined
        }
    }

    func request(_ kind: PermissionKind) async -> PermissionState { state(kind) }
    func openSystemSettings(_ kind: PermissionKind) {}
}
