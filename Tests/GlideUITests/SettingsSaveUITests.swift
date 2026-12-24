import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// UI, status item menu, quit confirmation, updater integration, and pictures in Polish and English.
@MainActor
final class SettingsSaveUITests: XCTestCase {
    private final class StubPermissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    override func setUp() async throws {
        usePolishInterface()
        UIQuitAction.handler = nil
    }

    override func tearDown() async throws {
        UIQuitAction.handler = nil
        AccessibleTexts.enable(false)
    }

    // MARK: Settings footer, StatusItem menu, Onboarding, AI section separation

    func testStatusItemMenuShowsSaveErrorWithAdviceAndClearsOnRecovery() {
        let suite = "app.hyperglide.tests.status-save-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        defer { InMemoryDefaults().removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let saveStatus = SettingsSaveStatus()
        let controller = StatusItemController(
            settings: settings,
            hotKeyName: "",
            onShowPanel: {},
            onStopTask: {},
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onQuit: {},
            studioMode: GlideStudioMode(defaults: defaults),
            saveStatus: saveStatus
        )
        defer { controller.removeStatusItemForTesting() }

        let visibleTitles: () -> [String] = {
            controller.refreshLocalizedStrings()
            return (controller.menuForTesting?.items ?? []).filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
        }

        XCTAssertFalse(visibleTitles().contains("Nie udało się zapisać ustawień"))

        // Save failure in Polish.
        saveStatus.update(saveFailed: true, markerSaveFailed: false, damagedPrivacyMarkers: false)
        let plTitles = visibleTitles()
        XCTAssertTrue(plTitles.contains("Nie udało się zapisać ustawień"), "\(plTitles)")
        XCTAssertTrue(plTitles.contains("Uruchom Maca ponownie."), "\(plTitles)")

        // English localization.
        AppLocalization.shared.setSelection(.english)
        let enTitles = visibleTitles()
        XCTAssertTrue(enTitles.contains("Couldn't save settings"), "\(enTitles)")
        XCTAssertTrue(enTitles.contains("Restart your Mac."), "\(enTitles)")

        // Recovery clears menu items.
        saveStatus.update(saveFailed: false, markerSaveFailed: false, damagedPrivacyMarkers: false)
        XCTAssertFalse(visibleTitles().contains("Couldn't save settings"))
    }

    func testSettingsFooterReplacesAutosaveWithErrorAndStaysSeparateFromKeychainInAI() async throws {
        let suite = "app.hyperglide.tests.settings-save-ui-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        defer { InMemoryDefaults().removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let saveStatus = SettingsSaveStatus()

        let controller = SettingsWindowController(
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
            saveStatus: saveStatus,
            autosavesFrame: false
        )
        defer { controller.forceCloseForTesting() }

        // Clean state: sidebar shows Autosave, no error.
        let cleanTexts = try await renderedTexts(in: controller.windowForTesting)
        XCTAssertTrue(cleanTexts.contains("Autozapis"), "\(cleanTexts)")
        XCTAssertFalse(cleanTexts.contains("Nie udało się zapisać ustawień"))

        // Save failed: sidebar replaces Autosave with error + restart advice.
        saveStatus.update(saveFailed: true, markerSaveFailed: false, damagedPrivacyMarkers: false)
        let failedTexts = try await renderedTexts(in: controller.windowForTesting)
        XCTAssertFalse(failedTexts.contains("Autozapis"), "Autosave must not show while save failed: \(failedTexts)")
        XCTAssertTrue(failedTexts.contains { $0.contains("Nie udało się zapisać ustawień") }, "\(failedTexts)")
        XCTAssertTrue(failedTexts.contains { $0.contains("Uruchom Maca ponownie.") }, "\(failedTexts)")

        // AI section: Keychain error in AIProviderDetailView is separate from settings save status in sidebar.
        controller.navigateToAI(.provider(ModelPreset.openai.id))
        let aiTexts = try await renderedTexts(in: controller.windowForTesting)
        XCTAssertTrue(aiTexts.contains { $0.contains("Nie udało się zapisać ustawień") }, "Settings save status stays visible in AI section: \(aiTexts)")
        XCTAssertNil(controller.aiCenterForTesting.saveError, "Settings save failure must not masquerade as a Keychain error")

        // Recovery brings Autosave back.
        controller.selectSection(.behavior)
        saveStatus.update(saveFailed: false, markerSaveFailed: false, damagedPrivacyMarkers: false)
        let recoveredTexts = try await renderedTexts(in: controller.windowForTesting)
        XCTAssertTrue(recoveredTexts.contains("Autozapis"), "\(recoveredTexts)")
        XCTAssertFalse(recoveredTexts.contains { $0.contains("Nie udało się zapisać ustawień") })
    }

    func testOnboardingShowsSharedSaveStatusViewWhenSaveFails() async throws {
        let suite = "app.hyperglide.tests.onboarding-save-ui-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        defer { InMemoryDefaults().removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] })
        keys.usesKeychain = false
        let saveStatus = SettingsSaveStatus()
        saveStatus.update(saveFailed: true, markerSaveFailed: false, damagedPrivacyMarkers: false)

        let onboarding = OnboardingWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: StubPermissions(),
            hotKeyName: "",
            keys: keys,
            codexStatusProvider: { nil },
            codexAccount: { CodexAccountMark(revision: 0, signedIn: false) },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                    listProviderModels: { _, _ in [] },
                    openCodeSignIn: { .absent }
                )
            },
            saveStatus: saveStatus
        )
        defer { onboarding.windowForTesting.close() }

        let texts = try await renderedTexts(in: onboarding.windowForTesting)
        XCTAssertTrue(texts.contains { $0.contains("Nie udało się zapisać ustawień") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.contains("Uruchom Maca ponownie.") }, "\(texts)")
    }

    // MARK: Quitting (menu, ⌘Q, external)

    func testUserQuitFromMenuAndCmdQAsksOnlyWhenSaveFailedNotDuringNormalWait() async throws {
        let disk = try FakeSettingsDisk()
        defer { disk.cleanup() }
        let clock = FakeSettingsSaveClock()
        let saveStatus = SettingsSaveStatus()
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        let monitor = SettingsSaveMonitor(
            domain: disk.domain, plistURL: disk.plistURL, store: disk,
            markerStore: PrivacyMarkerStore(folder: disk.folder),
            status: saveStatus, clock: clock, readFile: { SettingsFile.read($0) }
        )
        disk.trackedDefaults.setWriteHandler { [weak monitor] key, value in
            MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
        }
        clock.onAfterFire = { [weak monitor] in await monitor?.drainChecksForTesting() }
        await clock.advance(by: 15)

        var prompts = 0
        var answer = false
        var terminated = 0
        let quitCoordinator = QuitConfirmationCoordinator(
            shouldAsk: { saveStatus.blocksUserQuit },
            confirm: { prompts += 1; return answer },
            terminate: { terminated += 1 }
        )

        // 1. Clean state: menu quit does not prompt.
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        let statusItem = StatusItemController(
            settings: settings, hotKeyName: "", onShowPanel: {}, onStopTask: {}, onNewConversation: {},
            onSettings: {}, onSetup: {}, onQuit: { quitCoordinator.requestUserQuit() },
            studioMode: GlideStudioMode(defaults: disk.trackedDefaults), saveStatus: saveStatus
        )
        defer { statusItem.removeStatusItemForTesting() }

        let quitIndex = try XCTUnwrap(statusItem.menuForTesting?.items.firstIndex { $0.keyEquivalent == "q" })
        statusItem.menuForTesting?.performActionForItem(at: quitIndex)
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(terminated, 1)

        // 2. Normal 15 s wait (not failed yet): menu quit and ⌘Q do NOT prompt.
        disk.trackedDefaults.set("opus", forKey: "model")
        await clock.advance(by: 10)
        XCTAssertFalse(saveStatus.blocksUserQuit)

        UIQuitAction.handler = { quitCoordinator.requestUserQuit() }
        let window = UIEditableWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let cmdQ = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                  timestamp: 0, windowNumber: 0, context: nil,
                                                  characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12))
        XCTAssertTrue(window.performKeyEquivalent(with: cmdQ))
        XCTAssertEqual(prompts, 0, "must not prompt during normal wait")
        XCTAssertEqual(terminated, 2)

        // 3. Confirmed save failure (30 s): menu quit and ⌘Q prompt. Cancel does not terminate.
        await clock.advance(by: 20)
        XCTAssertTrue(saveStatus.blocksUserQuit)
        answer = false
        statusItem.menuForTesting?.performActionForItem(at: quitIndex)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(terminated, 2, "Cancel keeps app running")

        // ⌘Q with Quit anyway terminates.
        answer = true
        XCTAssertTrue(window.performKeyEquivalent(with: cmdQ))
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(terminated, 3)

        // 4. External termination (`applicationShouldTerminate`): NEVER prompts even when save failed.
        XCTAssertEqual(QuitConfirmationCoordinator.externalTerminationReply, .terminateNow)
        XCTAssertEqual(prompts, 2, "external termination never asks")
    }

    /// Quit confirmation alert must never block macOS logout, restart, or shutdown.
    func testQuitAlertDoesNotPreventLogoutOrShutdown() {
        let alert = QuitConfirmationCoordinator.makeAlert()
        XCTAssertFalse(
            alert.window.preventsApplicationTerminationWhenModal,
            "modal quit confirmation must allow system logout/restart/shutdown"
        )
    }

    // MARK: Update with unsaved settings before and after swap

    func testUpdateWaitsUpToFifteenSecondsAndSucceedsWhenDiskConfirmsInTime() async throws {
        let disk = try FakeSettingsDisk()
        defer { disk.cleanup() }
        let clock = FakeSettingsSaveClock()
        let saveStatus = SettingsSaveStatus()
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        let monitor = SettingsSaveMonitor(
            domain: disk.domain, plistURL: disk.plistURL, store: disk,
            markerStore: PrivacyMarkerStore(folder: disk.folder),
            status: saveStatus, clock: clock, readFile: { SettingsFile.read($0) }
        )
        disk.trackedDefaults.setWriteHandler { [weak monitor] key, value in
            MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
        }
        clock.onAfterFire = { [weak monitor] in await monitor?.drainChecksForTesting() }
        await clock.advance(by: 15)

        let rig = try UpdateRig(settings: AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"]))
        rig.coordinator.hasPendingSettingsSave = { monitor.hasPendingChanges }
        rig.coordinator.cancelSettingsSaveWait = { monitor.cancelPendingWait() }
        rig.coordinator.waitForSettingsSave = { isCancelled in await monitor.waitForPendingSave(isCancelled: isCancelled) }
        await rig.makeReady()

        // Change a controlled setting right before clicking Restart (not yet on disk).
        disk.trackedDefaults.set("opus", forKey: "model")

        let restartTask = Task { await rig.press(\.onRestart) }
        await clock.settle()
        XCTAssertEqual(rig.environment.log, [], "waits before staging/replacing")
        XCTAssertEqual(rig.model.waitingFor, .savingSettings, "shows waiting state while confirming save")

        // Disk confirms at 10 s (within 15 s) -> update swaps within 0.5 s!
        await clock.advance(by: 10)
        try disk.flushToDisk()
        await clock.advance(by: 0.5)
        await restartTask.value

        XCTAssertEqual(rig.environment.log, ["stage", "replace"])
        XCTAssertNil(rig.model.waitingFor)
    }

    func testUpdateWaitsAtMostFifteenSecondsAndBlocksWithoutSwappingIfUnconfirmed() async throws {
        let disk = try FakeSettingsDisk()
        defer { disk.cleanup() }
        let clock = FakeSettingsSaveClock()
        let saveStatus = SettingsSaveStatus()
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        let monitor = SettingsSaveMonitor(
            domain: disk.domain, plistURL: disk.plistURL, store: disk,
            markerStore: PrivacyMarkerStore(folder: disk.folder),
            status: saveStatus, clock: clock, readFile: { SettingsFile.read($0) }
        )
        disk.trackedDefaults.setWriteHandler { [weak monitor] key, value in
            MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
        }
        clock.onAfterFire = { [weak monitor] in await monitor?.drainChecksForTesting() }
        await clock.advance(by: 15)

        let rig = try UpdateRig(settings: AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"]))
        rig.blocker = { moment in
            moment == .restart && saveStatus.blocksUpdate ? .settingsSaveFailed : nil
        }
        rig.coordinator.hasPendingSettingsSave = { monitor.hasPendingChanges }
        rig.coordinator.cancelSettingsSaveWait = { monitor.cancelPendingWait() }
        rig.coordinator.waitForSettingsSave = { isCancelled in await monitor.waitForPendingSave(isCancelled: isCancelled) }
        await rig.makeReady()

        // 1. Fresh change doesn't flush within 15 s: does NOT swap and does NOT falsely mark `.failed`.
        disk.trackedDefaults.set("opus", forKey: "model")

        let restartTask = Task { await rig.press(\.onRestart) }
        await clock.settle()
        await clock.advance(by: 15.5)
        await restartTask.value

        XCTAssertEqual(rig.environment.log, [], "must not swap files when settings didn't reach disk")
        XCTAssertEqual(rig.model.waitingFor, .savingSettings)
        XCTAssertNil(saveStatus.issue, "15 s timeout on fresh change must not declare saveFailed")
        XCTAssertTrue(rig.window.isOpen)

        // 2. Once monitor hits 30 s and confirms `.saveFailed`, update window updates to `.settingsSaveFailed` with Mac restart advice.
        await clock.advance(by: 15)
        XCTAssertEqual(saveStatus.issue, .saveFailed)
        rig.wait(1)
        XCTAssertEqual(rig.model.waitingFor, .settingsSaveFailed)
        XCTAssertEqual(rig.announced.last, "Nie udało się zapisać ustawień. Uruchom Maca ponownie.")
    }

    /// Clicking "Later" while the update waits for settings to save stops the update completely —
    /// nothing is staged or replaced even once settings finish saving.
    func testClickingLaterDuringUpdateSettingsWaitStopsUpdateAndNeverReplaces() async throws {
        let disk = try FakeSettingsDisk()
        defer { disk.cleanup() }
        let clock = FakeSettingsSaveClock()
        let saveStatus = SettingsSaveStatus()
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        let monitor = SettingsSaveMonitor(
            domain: disk.domain, plistURL: disk.plistURL, store: disk,
            markerStore: PrivacyMarkerStore(folder: disk.folder),
            status: saveStatus, clock: clock, readFile: { SettingsFile.read($0) }
        )
        disk.trackedDefaults.setWriteHandler { [weak monitor] key, value in
            MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
        }
        clock.onAfterFire = { [weak monitor] in await monitor?.drainChecksForTesting() }
        await clock.advance(by: 15)

        let rig = try UpdateRig(settings: AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"]))
        rig.coordinator.hasPendingSettingsSave = { monitor.hasPendingChanges }
        rig.coordinator.cancelSettingsSaveWait = { monitor.cancelPendingWait() }
        rig.coordinator.waitForSettingsSave = { isCancelled in await monitor.waitForPendingSave(isCancelled: isCancelled) }
        await rig.makeReady()

        disk.trackedDefaults.set("opus", forKey: "model")
        let restartTask = Task { await rig.press(\.onRestart) }
        await clock.settle()
        XCTAssertEqual(rig.model.waitingFor, .savingSettings)

        // User clicks "Later" during wait.
        await rig.press(\.onLater)
        XCTAssertFalse(rig.window.isOpen)

        // Settings finish flushing to disk -> update must NOT resume, stage, or replace!
        try disk.flushToDisk()
        await clock.advance(by: 1)
        await restartTask.value
        XCTAssertEqual(rig.environment.log, [], "Later during wait must stop the update completely")
    }

    func testUpdateStopsBeforeSwapIfUnsavedChangeAppearsDuringStageAndNeverAsksAfterSwap() async throws {
        let disk = try FakeSettingsDisk()
        defer { disk.cleanup() }
        let clock = FakeSettingsSaveClock()
        let saveStatus = SettingsSaveStatus()
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        let monitor = SettingsSaveMonitor(
            domain: disk.domain, plistURL: disk.plistURL, store: disk,
            markerStore: PrivacyMarkerStore(folder: disk.folder),
            status: saveStatus, clock: clock, readFile: { SettingsFile.read($0) }
        )
        disk.trackedDefaults.setWriteHandler { [weak monitor] key, value in
            MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
        }
        clock.onAfterFire = { [weak monitor] in await monitor?.drainChecksForTesting() }
        await clock.advance(by: 15)

        let rig = try UpdateRig(settings: AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"]))
        rig.blocker = { moment in
            moment == .restart && saveStatus.blocksUpdate ? .settingsSaveFailed : nil
        }
        rig.coordinator.hasPendingSettingsSave = { monitor.hasPendingChanges }
        rig.coordinator.cancelSettingsSaveWait = { monitor.cancelPendingWait() }
        rig.coordinator.waitForSettingsSave = { isCancelled in await monitor.waitForPendingSave(isCancelled: isCancelled) }
        await rig.makeReady()

        // A change happens DURING stage() and never reaches disk -> staged copy discarded, no swap!
        rig.environment.duringStage = {
            disk.trackedDefaults.set("haiku", forKey: "model")
        }
        let restartTask = Task { await rig.press(\.onRestart) }
        await clock.settle()
        await clock.advance(by: 15.5)
        await restartTask.value

        XCTAssertEqual(rig.environment.log, ["stage", "discard staged"], "never swaps when change during stage fails to save")
        XCTAssertEqual(rig.model.waitingFor, .savingSettings)

        // Version withdrawn during post-stage settings wait -> discards staged copy and does NOT replace!
        try disk.flushToDisk()
        await monitor.verifyNow()
        rig.environment.log = []
        rig.environment.duringStage = {
            disk.trackedDefaults.set("opus", forKey: "model")
        }
        let withdrawTask = Task { await rig.press(\.onRestart) }
        await clock.settle()
        rig.environment.manifest = .success(try FakeUpdateEnvironment.manifest(build: 30))
        _ = await rig.updater.checkNow()
        try disk.flushToDisk()
        await clock.advance(by: 1)
        await withdrawTask.value
        XCTAssertEqual(rig.environment.log, ["stage", "fetch", "discard staged", "discard package"], "withdrawn version must not replace after wait")

        // Restore available update, confirm disk, swap and verify post-swap quit never asks.
        rig.environment.manifest = .success(try FakeUpdateEnvironment.manifest(build: 31))
        rig.environment.now += Updater.checkInterval
        await rig.makeReady()
        rig.environment.duringStage = {}
        await rig.press(\.onRestart)
        XCTAssertEqual(rig.environment.log, ["stage", "replace"])

        XCTAssertEqual(QuitConfirmationCoordinator.externalTerminationReply, .terminateNow)
    }

    func testUpdateQuietTreatsSettingsSaveFailedLikeUnsavedDraft() throws {
        let suite = "app.hyperglide.tests.update-quiet-save-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            InMemoryDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] })
        keys.usesKeychain = false
        let studio = GlideStudioMode(defaults: defaults)
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)
        defer { panel.hide() }
        let voiceModel = VoiceModelStore(root: folder, observeMemoryPressure: false)

        var failed = true
        let quiet = UpdateQuiet(
            settings: settings, panel: panel, studio: studio, voiceModel: voiceModel,
            agentIsBusy: { false }, commandIsBusy: { false }, voiceIsActive: { false },
            clip: { nil }, onboarding: { nil }, settingsWindow: { nil },
            settingsSaveFailed: { failed }, windows: { [] }
        )

        XCTAssertNil(quiet.blocker(for: .prompt), "like draft: does not hide the update window")
        XCTAssertEqual(quiet.blocker(for: .restart), .settingsSaveFailed)
        XCTAssertEqual(UpdateBlocker.settingsSaveFailed.message, "Nie udało się zapisać ustawień. Uruchom Maca ponownie.")

        AppLocalization.shared.setSelection(.english)
        XCTAssertEqual(UpdateBlocker.settingsSaveFailed.message, "Couldn't save settings. Restart your Mac.")

        failed = false
        XCTAssertNil(quiet.blocker(for: .restart))
    }

    // MARK: Evidence snapshots (PL & EN)

    /// Renders PL & EN screenshots of the Settings footer with save error, quit prompt, and status menu text dump
    /// into `HG_EVIDENCE_03` (default `/private/tmp/hyperglide-evidence-03`).
    func testCaptureEvidenceSnapshotsPLAndEN() async throws {
        let folder = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["HG_EVIDENCE_03"] ?? "/private/tmp/hyperglide-evidence-03",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)

            let suite = "app.hyperglide.tests.evidence-\(code)-\(UUID().uuidString)"
            let defaults = InMemoryDefaults(suiteName: suite)!
            defer { InMemoryDefaults().removePersistentDomain(forName: suite) }
            let settings = AppSettings(defaults: defaults, preferredLanguages: [language == .polish ? "pl-PL" : "en-US"])
            settings.cliInstallCheck = { _ in false }
            let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { [weak settings] in settings?.keyAddress(for: $0) })
            keys.usesKeychain = false
            let saveStatus = SettingsSaveStatus()
            saveStatus.update(saveFailed: true, markerSaveFailed: false, damagedPrivacyMarkers: false)

            // 1. Settings window footer with save error.
            let controller = SettingsWindowController(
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
                saveStatus: saveStatus,
                autosavesFrame: false
            )
            defer { controller.forceCloseForTesting() }
            controller.selectSection(.behavior)
            try await settle(controller.windowForTesting)
            try capture(controller.windowForTesting, to: folder.appendingPathComponent("settings-footer-error-\(code).png"))

            // 2. Status item menu text.
            let statusItem = StatusItemController(
                settings: settings,
                hotKeyName: settings.hotKey.displayName,
                onShowPanel: {},
                onStopTask: {},
                onNewConversation: {},
                onSettings: {},
                onSetup: {},
                onQuit: {},
                studioMode: GlideStudioMode(defaults: defaults),
                saveStatus: saveStatus
            )
            defer { statusItem.removeStatusItemForTesting() }
            statusItem.refreshLocalizedStrings()
            let menuLines = (statusItem.menuForTesting?.items ?? [])
                .filter { !$0.isHidden }
                .map { item -> String in
                    if item.isSeparatorItem { return "---" }
                    let prefix = item.image != nil ? "[icon] " : ""
                    let key = item.keyEquivalent.isEmpty ? "" : " (⌘\(item.keyEquivalent.uppercased()))"
                    return "\(prefix)\(item.title)\(key)"
                }
            let menuDump = menuLines.joined(separator: "\n") + "\n"
            try menuDump.write(to: folder.appendingPathComponent("status-menu-\(code).txt"), atomically: true, encoding: .utf8)

            // 3. Quit confirmation alert.
            let alert = QuitConfirmationCoordinator.makeAlert()
            alert.layout()
            try captureAlert(alert, to: folder.appendingPathComponent("quit-prompt-\(code).png"))
        }
    }

    // MARK: Helpers

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func capture(_ window: NSWindow, to url: URL) throws {
        XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000, url.lastPathComponent)
    }

    private func captureAlert(_ alert: NSAlert, to url: URL) throws {
        let window = alert.window
        let dark = NSAppearance(named: .darkAqua)
        window.appearance = dark
        window.contentView?.appearance = dark
        window.backgroundColor = NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 1)
        window.isOpaque = true
        guard let view = window.contentView else { return XCTFail("no alert contentView") }
        view.layoutSubtreeIfNeeded()
        // Render offscreen over the dark alert surface so white dark-mode text is crisp on macOS 27.
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return XCTFail("no bitmap rep for alert")
        }
        dark?.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        let image = NSImage(size: view.bounds.size)
        image.lockFocus()
        NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 1).setFill()
        NSRect(origin: .zero, size: view.bounds.size).fill()
        rep.draw(in: NSRect(origin: .zero, size: view.bounds.size), from: .zero, operation: .sourceOver,
                 fraction: 1, respectFlipped: false, hints: nil)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let flattened = NSBitmapImageRep(data: tiff),
              let png = flattened.representation(using: .png, properties: [:]) else {
            return XCTFail("couldn't encode alert PNG")
        }
        try png.write(to: url)
        XCTAssertGreaterThan(png.count, 5_000, url.lastPathComponent)
    }

    private func renderedTexts(in window: NSWindow) async throws -> [String] {
        AccessibleTexts.enable(true)
        _ = AccessibleTexts.all(in: window)
        try await settle(window)
        return AccessibleTexts.all(in: window)
    }
}
