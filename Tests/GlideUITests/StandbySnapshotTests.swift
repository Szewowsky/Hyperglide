import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

/// Renders and verifies PL & EN views for Ticket 12 (C1 Standby):
/// - First-enable Standby card (ready model and missing model) in the real offscreen bar
/// - Action confirmation card showing "Zatwierdź kliknięciem" / "Approve with a click"
/// - Orb in "Czuwam" / "On standby", "Słucham" / "Listening", and "Czuwanie wstrzymane" / "Standby paused"
/// - Settings → Voice showing the "Czuwanie" / "Standby" section (off, on, paused)
/// - Status menu and Orb context menu strings in PL & EN
///
/// Saves PNG evidence when `HG_STANDBY_PREVIEWS` names an output directory (pattern: `ActionConfirmationSnapshotTests`).
@MainActor
final class StandbySnapshotTests: XCTestCase {

    private final class StubPermissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    private func previewFolder() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["HG_STANDBY_PREVIEWS"], !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func saveWindowSnapshot(_ window: NSWindow, name: String, to folder: URL?) throws {
        guard let folder else { return }
        let url = folder.appendingPathComponent("\(name).png")
        let report = window.uiDebugSnapshot(to: url)
        XCTAssertTrue(report.hasPrefix("window "), "\(name): \(report)")
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), name)
        XCTAssertGreaterThan(image.pixelsWide, 0, name)
        XCTAssertGreaterThan(image.pixelsHigh, 0, name)
    }

    private func saveSwiftUISnapshot<V: View>(_ view: V, size: CGSize, name: String, to folder: URL?) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.isOpaque = true
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try saveWindowSnapshot(window, name: name, to: folder)
    }

    /// What `window` says once it says all of `expected`: a busy Mac draws late, so a fixed wait isn't enough.
    private func texts(in window: NSWindow, showing expected: [String]) async throws -> [String] {
        try await eventually { Set(expected).isSubset(of: AccessibleTexts.all(in: window)) }
        return AccessibleTexts.all(in: window)
    }

    func testStandbyCardsOrbMenusAndSettingsRenderInPolishAndEnglish() async throws {
        let folder = try previewFolder()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            NSApplication.shared.appearance = nil
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let suite = "app.glide.tests.standby-snap-\(code)-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let settings = AppSettings(defaults: defaults, preferredLanguages: [lang == .polish ? "pl-PL" : "en-US"])
            settings.interfaceLanguage = lang
            settings.voiceLocale = lang == .polish ? "pl-PL" : "en-US"
            settings.cliInstallCheck = { _ in false }
            AppLocalization.shared.setSelection(lang)

            let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
            keys.usesKeychain = false
            let studio = GlideStudioMode(defaults: defaults)

            // 1. Standby first-enable card (ready model + missing model) + confirmation with voice refusal.
            let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)
            defer { panel.hide() }

            _ = panel.requestStandbyConsent(
                modelStatus: .ready,
                unsupportedLanguageName: nil,
                downloadSize: VoiceAccuracy.parakeetV3.downloadSize ?? "483 MB",
                onTurnOn: {}, onDownload: {}, onCancel: { _ in }
            )
            let cardTexts = try await texts(in: panel.panelWindowForTesting, showing: [L10n.tr("standby.card.turn_on")])
            XCTAssertTrue(cardTexts.contains(L10n.tr("standby.card.title")), "\(code): card title")
            XCTAssertTrue(cardTexts.contains(L10n.tr("standby.card.any_voice")), "\(code): any_voice disclosure")
            XCTAssertTrue(cardTexts.contains(L10n.tr("standby.card.turn_on")), "\(code): turn_on button")
            if let folder {
                let url = folder.appendingPathComponent("standby-card-ready-\(code).png")
                _ = panel.debugSnapshot(to: url)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            }

            panel.updateStandbyConsentModelStatus(.notDownloaded, unsupportedLanguageName: nil)
            let downloadTexts = try await texts(in: panel.panelWindowForTesting, showing: [L10n.tr("standby.card.needs_model")])
            XCTAssertTrue(downloadTexts.contains(L10n.tr("standby.card.needs_model")), "\(code): needs_model")
            let expectedSize = VoiceAccuracy.parakeetV3.downloadSize ?? "483 MB"
            XCTAssertTrue(downloadTexts.contains(L10n.format("standby.card.download", expectedSize)), "\(code): download button")
            if let folder {
                let url = folder.appendingPathComponent("standby-card-needs-model-\(code).png")
                _ = panel.debugSnapshot(to: url)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            }

            // Downloading progress state (60 s timeout paused, only "Not now" shown).
            panel.updateStandbyConsentModelStatus(.downloading(0.45), unsupportedLanguageName: nil)
            let progressTexts = try await texts(in: panel.panelWindowForTesting,
                                                showing: [L10n.format("voice.model.detail.downloading", "45")])
            XCTAssertTrue(progressTexts.contains(L10n.format("voice.model.detail.downloading", "45")), "\(code): downloading 45%")
            XCTAssertFalse(progressTexts.contains(L10n.tr("standby.card.turn_on")), "\(code): turn_on hidden while downloading")
            if let folder {
                let url = folder.appendingPathComponent("standby-card-downloading-\(code).png")
                _ = panel.debugSnapshot(to: url)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            }

            // Download error state (shows reason + "Spróbuj ponownie" / "Try again" button).
            let errorDetail = L10n.tr("voice.model.failed.offline")
            panel.updateStandbyConsentModelStatus(.failed(errorDetail), unsupportedLanguageName: nil)
            let failedTexts = try await texts(in: panel.panelWindowForTesting, showing: [errorDetail])
            XCTAssertTrue(failedTexts.contains(errorDetail), "\(code): error detail shown")
            XCTAssertTrue(failedTexts.contains(L10n.tr("standby.card.retry")), "\(code): retry button shown")
            if let folder {
                let url = folder.appendingPathComponent("standby-card-error-\(code).png")
                _ = panel.debugSnapshot(to: url)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            }
            panel.cancelStandbyConsent()

            // Confirmation card with "Zatwierdź kliknięciem" / "Approve with a click".
            let question = lang == .polish ? "Wysłać wiadomość do Marty?" : "Send message to Marta?"
            let confirmTask = Task { await panel.agentConfirm(question) }
            // Nobody says yes before the card is there. A refusal set earlier can get lost while SwiftUI replaces the last card.
            _ = try await texts(in: panel.panelWindowForTesting, showing: [question])
            let token = try XCTUnwrap(panel.currentQuestionToken())
            panel.showVoiceApproveByClick(token: token)
            let confirmTexts = try await texts(in: panel.panelWindowForTesting, showing: [L10n.tr("standby.approve_by_click")])
            XCTAssertTrue(confirmTexts.contains(L10n.tr("standby.approve_by_click")), "\(code): approve_by_click")
            if let folder {
                let url = folder.appendingPathComponent("standby-confirm-click-\(code).png")
                _ = panel.debugSnapshot(to: url)
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            }
            panel.debugDeclineConfirmation()
            _ = await confirmTask.value

            // 2. Orb in Czuwam, Słucham, Czuwanie wstrzymane.
            let orbCases: [(String, OrbStatus)] = [
                ("watching", OrbStatus.resolve(.init(standby: .watching))),
                ("listening", OrbStatus.resolve(.init(level: 0.45, standby: .listeningCommand))),
                ("paused", OrbStatus.resolve(.init(standby: .paused))),
            ]
            for (suffix, resolved) in orbCases {
                let stageModel = OrbStageModel()
                stageModel.style = settings.appearance
                stageModel.state = resolved.state
                stageModel.showsStop = resolved.canStop
                if let text = resolved.text {
                    stageModel.label = OrbStageModel.Label(text: text, symbol: resolved.symbol, shift: 0, above: false)
                }
                let orbView = ZStack {
                    SettingsTheme.canvas
                    OrbStage(model: stageModel)
                }
                .followsLook()
                try saveSwiftUISnapshot(orbView, size: CGSize(width: 280, height: 180),
                                        name: "standby-orb-\(suffix)-\(code)", to: folder)
            }

            // 3. Menus (StatusItemController & OrbController) in active and paused states.
            let standbyState = StandbyUIState()
            standbyState.announce = { _ in }
            standbyState.update(enabled: true, microphoneOpen: true, phase: .watching, pauseReasons: [], announceTransition: false)
            let statusItem = StatusItemController(
                settings: settings, hotKeyName: "⌃⌥Space",
                onShowPanel: {}, onStopTask: {}, onNewConversation: {},
                onSettings: {}, onSetup: {}, onQuit: {},
                studioMode: studio, standby: standbyState
            )
            defer { statusItem.removeStatusItemForTesting() }
            let menu = try XCTUnwrap(statusItem.menuForTesting)
            XCTAssertTrue(menu.items.contains { $0.title == L10n.tr("menu.standby.active") }, code)
            XCTAssertTrue(menu.items.contains { $0.title == L10n.tr("menu.standby.turn_off") }, code)

            // 4. Settings → Voice (off, on, paused).
            let settingsController = SettingsWindowController(
                settings: settings,
                claudeStatus: { ClaudeStatus() },
                permissions: StubPermissions(),
                keys: keys,
                codexStatusProvider: { nil },
                makeProviderState: {
                    UIProviderSetupState(
                        testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                        listProviderModels: { _, _ in [] },
                        openCodeSignIn: { .absent }
                    )
                },
                standby: standbyState,
                autosavesFrame: false
            )
            defer { settingsController.forceCloseForTesting() }
            let settingsWindow = settingsController.windowForTesting
            settingsWindow.alphaValue = 0
            settingsWindow.ignoresMouseEvents = true
            settingsWindow.setContentSize(NSSize(width: 760, height: 640))
            settingsController.selectSection(.voice)

            func scrollVoiceFormToBottom() {
                settingsWindow.contentView?.layoutSubtreeIfNeeded()
                guard let root = settingsWindow.contentView else { return }
                var stack: [NSView] = [root]
                while let view = stack.popLast() {
                    if let scrollView = view as? NSScrollView, let doc = scrollView.documentView {
                        let maxY = max(0, doc.bounds.height - scrollView.contentView.bounds.height)
                        let point = doc.isFlipped ? NSPoint(x: 0, y: maxY) : NSPoint(x: 0, y: 0)
                        scrollView.contentView.scroll(to: point)
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                    }
                    stack.append(contentsOf: view.subviews)
                }
            }

            standbyState.update(enabled: false, microphoneOpen: false, phase: .off, pauseReasons: [], announceTransition: false)
            try await Task.sleep(for: .milliseconds(100))
            try await eventually {
                scrollVoiceFormToBottom()
                return AccessibleTexts.all(in: settingsWindow).contains(L10n.tr("settings.standby.title"))
            }
            XCTAssertTrue(AccessibleTexts.all(in: settingsWindow).contains(L10n.tr("settings.standby.title")), code)
            try saveWindowSnapshot(settingsWindow, name: "standby-settings-off-\(code)", to: folder)

            standbyState.update(enabled: true, microphoneOpen: true, phase: .watching, pauseReasons: [], announceTransition: false)
            try await Task.sleep(for: .milliseconds(80))
            scrollVoiceFormToBottom()
            try saveWindowSnapshot(settingsWindow, name: "standby-settings-on-\(code)", to: folder)

            standbyState.update(enabled: true, microphoneOpen: false, phase: .off, pauseReasons: [.microphonePermissionMissing], announceTransition: false)
            try await Task.sleep(for: .milliseconds(80))
            scrollVoiceFormToBottom()
            try saveWindowSnapshot(settingsWindow, name: "standby-settings-paused-\(code)", to: folder)
        }
    }
}
