import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// "Is it quiet?" against the app's real parts: the bar, presentation mode, setup, Settings, an Astra clip and the voice
/// model. The agent, the commands and the microphone are only told as busy. No window reaches the screen.
@MainActor
final class UpdateQuietTests: XCTestCase {
    private final class Permissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    private final class Registrar: HotKeyRegistrar {
        final class Registration: HotKeyRegistration { func unregister() {} }
        func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                      onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? { Registration() }
    }

    private var suite = ""
    private var folder: URL!
    private var settings: AppSettings!
    private var keys: APIKeyStore!
    private var panel: CommandPanelController!
    private var studio: GlideStudioMode!
    private var shortcuts: ShortcutCenter!
    private var loadedSettingsWindow: SettingsWindowController?
    private var settingsWindow: SettingsWindowController {
        if let loadedSettingsWindow { return loadedSettingsWindow }
        // Created only by tests that inspect Settings (and its AudioInputDeviceCatalog).
        let controller = SettingsWindowController(
            settings: settings, claudeStatus: { ClaudeStatus() }, permissions: Permissions(), shortcuts: shortcuts, keys: keys,
            codexStatusProvider: { nil }, makeProviderState: { Self.providerState() }, autosavesFrame: false)
        hide(controller.windowForTesting)
        loadedSettingsWindow = controller
        return controller
    }
    private var onboarding: OnboardingWindowController?
    private var clip: AstraClipController?
    private var agentBusy = false, commandBusy = false, voiceActive = false
    private var voiceModel: VoiceModelStore!
    private var extraWindows: [NSWindow] = []

    override func setUp() async throws {
        usePolishInterface()
        suite = "app.glide.tests.update-quiet-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        studio = GlideStudioMode(defaults: defaults)
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)
        shortcuts = ShortcutCenter(settings: settings, registrar: Registrar())
        voiceModel = VoiceModelStore(root: folder, observeMemoryPressure: false)
    }

    override func tearDown() async throws {
        panel.hide()
        loadedSettingsWindow?.forceCloseForTesting()
        loadedSettingsWindow = nil
        onboarding?.windowForTesting.close()
        extraWindows.forEach { $0.close() }
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private static func providerState() -> UIProviderSetupState {
        UIProviderSetupState(testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                             listProviderModels: { _, _ in [] }, openCodeSignIn: { .absent })
    }

    private func hide(_ window: NSWindow) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
    }

    private var skill: UpdateBlocker?

    private var quiet: UpdateQuiet {
        UpdateQuiet(settings: settings, panel: panel, studio: studio, voiceModel: voiceModel,
                    agentIsBusy: { self.agentBusy }, commandIsBusy: { self.commandBusy }, voiceIsActive: { self.voiceActive },
                    clip: { self.clip }, onboarding: { self.onboarding }, settingsWindow: { self.loadedSettingsWindow }, skill: { self.skill },
                    windows: { (self.loadedSettingsWindow.map { [$0.windowForTesting] } ?? []) + self.extraWindows })
    }

    private func check(_ expected: UpdateBlocker?, prompt: UpdateBlocker?? = .none, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(quiet.blocker(for: .restart), expected, "restart: \(message)", line: line)
        let atPrompt: UpdateBlocker? = if case let .some(given) = prompt { given } else { expected }
        XCTAssertEqual(quiet.blocker(for: .prompt), atPrompt, "prompt: \(message)", line: line)
    }

    // MARK: Decision 5

    func testNothingGoingOnIsQuiet() { check(nil) }

    func testATaskAndACommand() {
        agentBusy = true
        check(.task)
        agentBusy = false
        check(nil)
        commandBusy = true
        check(.command)
    }

    func testASkillAtWorkAndAPictureAPageMayStillRead() {
        skill = .task
        check(.task)
        skill = .skillFile
        check(.skillFile, prompt: .some(nil), "the news may show, the copy stays")
        skill = .skillSheet
        check(.skillSheet, prompt: .some(nil))
        skill = nil
        check(nil)
    }

    func testAPickedModelBeingChecked() {
        settings.modelReadinessCheck = { _, _ in try await Task.sleep(for: .seconds(60)); return nil }
        settings.requestModelSelection("opus", keys: keys) { _ in }
        check(.command, "a restart would forget the pick")
        settings.cancelModelSelection()
        check(nil)
    }

    func testListeningTheWordsStillOnTheirWayAndAReplyReadAloud() {
        panel.setListening(true)
        check(.voice)
        panel.setListening(false)
        check(nil)
        panel.beginVoiceTranscribing(preview: "otwórz kalendarz")
        check(.voice, "heard, not handed over yet")
        panel.clearVoiceTranscribing()
        check(nil)
        voiceActive = true // The microphone, a held shortcut or the voice reading.
        check(.voice)
    }

    func testAScreenStudioRecordingAndPresentationMode() {
        studio.isRecording = true
        check(.recording)
        studio.isRecording = false
        studio.isManual = true
        check(.presentation)
        studio.isManual = false
        check(nil)
    }

    func testAnAstraClipFromThePressToItsAnswer() async throws {
        var answer: CheckedContinuation<String, Never>?
        let clip = AstraClipController(isEnabled: true, startCapture: {}, finishCapture: { ([Data([1])], Data([2])) }, cancelCapture: {},
                                       analyze: { _, _, _ in await withCheckedContinuation { answer = $0 } })
        self.clip = clip
        check(nil)
        clip.shortcutPressed()
        try await eventually { clip.status == .recording }
        check(.clip, "recording")
        try await Task.sleep(for: .milliseconds(400)) // Longer than a tap.
        clip.shortcutReleased()
        try await eventually { answer != nil }
        check(.clip, "analyzing")
        clip.cancel()
        XCTAssertEqual(clip.status, .idle)
        check(.clip, "the request is still out")
        answer?.resume(returning: "opis")
        try await eventually { !clip.isConnectionInUse }
        check(nil)
    }

    func testAQuestionInTheBar() async throws {
        let answer = Task { await panel.agentConfirm("Wysłać?") }
        try await eventually { self.panel.hasPendingConfirmation }
        agentBusy = true // The task that asks waits too; the question is what the user can act on.
        check(.question)
        agentBusy = false
        panel.debugDeclineConfirmation()
        _ = await answer.value
        check(nil)
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        check(.question, "the card for Apple Speech")
        panel.cancelAppleSpeechConsent()
        check(nil)
    }

    // MARK: Setup and Settings

    func testOpenSetup() {
        let controller = OnboardingWindowController(
            settings: settings, claudeStatus: { ClaudeStatus() }, permissions: Permissions(), hotKeyName: "", keys: keys,
            codexStatusProvider: { nil }, codexAccount: { CodexAccountMark(revision: 0, signedIn: false) },
            makeProviderState: { Self.providerState() })
        hide(controller.windowForTesting)
        onboarding = controller
        check(nil)
        controller.windowForTesting.orderFrontRegardless()
        check(.setup)
    }

    func testAnUnsavedKeyInSettings() {
        settingsWindow.navigateToAI(.provider(ModelPreset.openai.id))
        check(nil, "looking alone is no edit")
        settingsWindow.aiCenterForTesting.providerState.keyDraft = "not-a-real-key"
        check(.settingsEdit)
        settingsWindow.aiCenterForTesting.providerState.keyDraft = ""
        check(nil)
        settingsWindow.aiCenterForTesting.providerState.customModel = "my-model"
        check(.settingsEdit, "a model typed, not saved")
    }

    func testAShortcutBeingRecordedAndASheetInSettings() async throws {
        let window = settingsWindow.windowForTesting
        shortcuts.beginRecording(for: .glide)
        check(.settingsEdit)
        shortcuts.endRecording()
        check(nil)
        window.orderFrontRegardless()
        check(nil, "an open window alone is no edit")
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
        hide(sheet)
        window.beginSheet(sheet) { _ in }
        try await eventually { window.attachedSheet != nil }
        check(.settingsEdit, "the editor of a command")
        window.endSheet(sheet)
        try await eventually { window.attachedSheet == nil }
        check(nil)
    }

    func testASignInWaitingInTheBrowser() async throws {
        _ = settingsWindow
        var finish: CheckedContinuation<CodexLoginOutcome, Never>?
        let model = CodexAccountStatusModel(check: { _ in .signedOut },
                                            signIn: { _, _, _ in await withCheckedContinuation { finish = $0 } },
                                            checksAutomatically: false)
        model.signIn(replacing: nil)
        try await eventually { finish != nil }
        check(.settingsEdit)
        finish?.resume(returning: .account(.signedOut))
        try await eventually { CodexAccountStatusModel.signInsUnderWay == 0 }
        check(nil)
    }

    // MARK: Only a restart would lose it

    func testADraftInTheBar() {
        panel.debugSetInput("  \n")
        check(nil, "nothing to lose")
        panel.debugSetInput("napisz do Ani")
        check(.draft, prompt: .some(nil))
    }

    func testAnEditorInAnotherWindow() async throws {
        let shelf = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
        for window in [shelf, sheet] {
            window.isReleasedWhenClosed = false
            hide(window)
        }
        extraWindows = [shelf]
        shelf.orderFrontRegardless()
        check(nil)
        shelf.beginSheet(sheet) { _ in }
        try await eventually { shelf.attachedSheet != nil }
        check(.openEditor, prompt: .some(nil))
        shelf.endSheet(sheet)
        try await eventually { shelf.attachedSheet == nil }
    }

    /// Asked and cancelled within one turn of the main actor, so the download itself never begins.
    func testAVoiceModelBeingDownloaded() {
        voiceModel.select(.parakeetV3)
        check(nil)
        voiceModel.prepare(allowDownload: true)
        XCTAssertEqual(voiceModel.state, .downloading(0))
        check(.voiceModelDownload, prompt: .some(nil))
        voiceModel.cancelPreparation()
        check(nil)
    }

    // MARK: From the click to the swap, with the real parts

    func testADraftKeyOrQuestionThatAppearsWhileInstallingStopsTheSwap() async throws {
        typealias Case = (name: String, expected: UpdateBlocker, begin: () async throws -> Void, end: () async -> Void)
        var answer: Task<Bool, Never>?
        let cases: [Case] = [
            ("draft", .draft, { self.panel.debugSetInput("napisz do Ani") }, { self.panel.debugSetInput("") }),
            ("key", .settingsEdit, {
                self.settingsWindow.navigateToAI(.provider(ModelPreset.openai.id))
                self.settingsWindow.aiCenterForTesting.providerState.keyDraft = "not-a-real-key"
            }, { self.settingsWindow.aiCenterForTesting.providerState.keyDraft = "" }),
            ("question", .question, {
                answer = Task { await self.panel.agentConfirm("Wysłać?") }
                try await eventually { self.panel.hasPendingConfirmation }
            }, {
                self.panel.debugDeclineConfirmation()
                _ = await answer?.value
            }),
            ("task", .task, { self.agentBusy = true }, { self.agentBusy = false }),
            ("recording", .recording, { self.studio.isRecording = true }, { self.studio.isRecording = false }),
            ("skill", .task, { self.skill = .task }, { self.skill = nil }),
            ("picture", .skillFile, { self.skill = .skillFile }, { self.skill = nil }),
            ("file sheet", .skillSheet, { self.skill = .skillSheet }, { self.skill = nil }),
        ]
        for item in cases {
            let rig = try UpdateRig(settings: settings)
            rig.blocker = { self.quiet.blocker(for: $0) }
            await rig.makeReady()
            var failure: Error?
            rig.environment.duringStage = { do { try await item.begin() } catch { failure = error } }
            rig.clock += 1
            await rig.coordinator.restart()
            if let failure { throw failure }
            XCTAssertEqual(rig.environment.log, ["stage", "discard staged"], item.name)
            XCTAssertEqual(rig.model.waitingFor, item.expected, item.name)
            rig.environment.log = []
            rig.environment.duringStage = {}
            await rig.coordinator.restart()
            XCTAssertEqual(rig.environment.log, [], "still there on the next click: \(item.name)")
            await item.end()
            await rig.coordinator.restart()
            XCTAssertEqual(rig.environment.log, ["stage", "replace"], item.name)
        }
    }
}
