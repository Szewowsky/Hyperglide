import AppKit
import ApplicationServices
import AVFoundation
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

private final class StubTrialMic: OpenMicrophone, @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private let onClose: () -> Void
    let notificationSource: AnyObject = NSObject()
    var isRunning: Bool { lock.withLock { open } }
    init(onClose: @escaping () -> Void = {}) { self.onClose = onClose }
    func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard open else { return false }
            open = false
            return true
        }
        if shouldClose { onClose() }
    }
}

private final class StubTrialAppleEngine: LiveSpeechEngine {
    var onText: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    func attach(_ sink: SpeechAudioSink) {}
    func startNextUtterance() {}
    func end() {}
}

@MainActor
private final class MockTicket08Permissions: PermissionsProviding {
    var osVersion: PermissionOSVersion = .macOS27_2
    var states: [PermissionKind: PermissionState] = [
        .screenRecording: .denied,
        .accessibility: .denied,
        .microphone: .notDetermined,
        .speechRecognition: .notDetermined,
    ]
    var openedSettings: [PermissionKind] = []
    var requested: [PermissionKind] = []
    var relaunchCount = 0
    var relaunchError: Error?
    var mockSettingsFrame: CGRect? = CGRect(x: 120, y: 200, width: 640, height: 480)
    var mockSettingsRunning = true
    var mockBundleURL: URL? = URL(fileURLWithPath: "/Applications/Hyperglide.app")
    var mockInstallState: PermissionBundleInstallState?

    func state(_ kind: PermissionKind) -> PermissionState {
        states[kind] ?? .notDetermined
    }

    func accessStatus(_ kind: PermissionKind) -> PermissionAccessStatus {
        guard state(kind) == .granted else { return .denied }
        if kind == .accessibility, osVersion.hasPerAppAccessibilityScope {
            return .grantedUnknownScope
        }
        return .granted
    }

    func request(_ kind: PermissionKind) async -> PermissionState {
        requested.append(kind)
        return state(kind)
    }

    func openSystemSettings(_ kind: PermissionKind) {
        openedSettings.append(kind)
    }

    func settingsWindowFrame() -> CGRect? {
        mockSettingsFrame
    }

    func isSystemSettingsRunning() -> Bool {
        mockSettingsRunning
    }

    func appBundleURL() -> URL? {
        mockBundleURL
    }

    func appBundleInstallState() -> PermissionBundleInstallState {
        mockInstallState ?? PermissionAppBundle.installState(for: mockBundleURL)
    }

    func relaunchApp() throws {
        relaunchCount += 1
        if let relaunchError {
            throw relaunchError
        }
    }
}

@MainActor
private final class RecordingExecutorDelegate: ActionExecutorDelegate {
    var failed: [(Action, String)] = []
    var missingPermissions: [PermissionRequirement] = []

    func executorWillPerform(_ action: Action, description: String) {}
    func executorDidFail(_ action: Action, error: String) { failed.append((action, error)) }
    func executorNeedsConfirmation(_ message: String) async -> Bool { true }
    func executorDidSay(_ text: String) {}
    func executorDidRequirePermission(_ requirement: PermissionRequirement) {
        missingPermissions.append(requirement)
    }
}

@MainActor
private final class StaticResolver: ElementResolving {
    var currentCanvas: GlideCore.Canvas = .unknown
    var lastObservation: ScreenObservation?
    var elements: [Int: ResolvedElement] = [:]

    func resolve(elementID: Int) -> ResolvedElement? { elements[elementID] }
}

@MainActor
private final class NoOpOverlay: OverlayPresenting {
    @discardableResult func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { UUID() }
    func removeAnnotation(_ id: UUID) {}
    func clearAnnotations() {}
    func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
    func hideAgentCursor() {}
    func showClickRipple(at point: CGPoint) {}
    func setWorking(_ working: Bool) {}
}

@MainActor
private final class FakeSession: ClaudeSessioning {
    var eventHandler: ((ClaudeEvent) -> Void)?
    var terminationHandler: ((String?) -> Void)?
    var isRunning = false
    var sent: [(text: String, image: Data?)] = []
    var interruptCount = 0

    func start() throws { isRunning = true }
    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        sent.append((text, imageJPEG))
    }
    func interrupt() { interruptCount += 1 }
    func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
    func shutdown() { isRunning = false }

    func reply(_ text: String) {
        eventHandler?(.messageStart)
        eventHandler?(.textDelta(text))
        eventHandler?(.messageStop)
        eventHandler?(.result(TurnResult(isError: false, subtype: "success", text: text)))
    }
}

@MainActor
private final class FakePerception: Perceiving {
    var observation: ScreenObservation
    var observeCalls = 0

    init(observation: ScreenObservation) {
        self.observation = observation
    }

    func observe(includeScreenshot: Bool) async -> ScreenObservation {
        observeCalls += 1
        var obs = observation
        obs.screenshotJPEG = includeScreenshot && obs.screenRecordingAvailable ? Data([0xFF, 0xD8, 0xFF]) : nil
        return obs
    }
}

@MainActor
private final class RecordingAgentUI: AgentUI {
    var phases: [AgentPhase] = []
    var said: [String] = []
    var errors: [String] = []
    var missingPermissions: [(PermissionRequirement, String?)] = []

    func agentPhaseChanged(_ phase: AgentPhase) { phases.append(phase) }
    func agentActivity(_ text: String?) {}
    func agentSaid(_ text: String) { said.append(text) }
    func agentError(_ text: String) { errors.append(text) }
    func agentConfirm(_ question: String) async -> Bool { true }
    func agentMetrics(_ metrics: TurnMetrics) {}
    func agentTaskStarted(_ instruction: String) {}
    func agentMissingPermission(_ requirement: PermissionRequirement, instruction: String?) {
        missingPermissions.append((requirement, instruction))
    }
}

@MainActor
private final class StubT3Env: T3ShelfEnvironment {
    var osVersion: PermissionOSVersion = .macOS27_3
    var hasAccessibilityPermission = true
    var deniedPIDs: Set<pid_t> = []
    var openedCount = 0
    var pastedDrafts: [String] = []
    var launchPID: pid_t = 4242

    func isAppControlDenied(pid: pid_t) async -> Bool { deniedPIDs.contains(pid) }

    func openOrActivateT3() async throws -> (pid: pid_t, isFrontmost: Bool) {
        openedCount += 1
        return (launchPID, true)
    }

    func waitUntilFrontmost(pid: pid_t, timeout: TimeInterval) async -> Bool { true }
    func inspectFocusedField(pid: pid_t) async -> T3FocusedFieldMetadata? { nil }
    func pasteIntoConfirmedEmptyPrompt(_ draft: String, pid: pid_t) async -> Bool {
        pastedDrafts.append(draft)
        return true
    }
    func copyToClipboard(_ text: String) -> Bool { true }
    func activeT3Recipient() -> T3ShelfRecipient? { nil }
    func userInputCount() -> UInt32 { 0 }
    func openNewDraft(pid: pid_t) async -> String? { "draft-1" }
    func inspectShelfRecipient(pid: pid_t, draftID: String?) async -> T3ShelfRecipient? { nil }
    func insertShelfText(_ text: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion?) async -> Bool { true }
    func insertShelfImage(_ png: Data, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async throws -> Bool { true }
    func insertShelfCaption(_ caption: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async -> T3ShelfCaptionResult { .verified }
}

@MainActor
final class PermissionOnboardingAndGuardTests: XCTestCase {
    private var suites: [String] = []
    private var tempDirs: [URL] = []

    override func setUp() async throws {
        AccessibleTexts.enable(true)
    }

    override func tearDown() {
        AccessibleTexts.enable(false)
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        AppLocalization.shared.resetToSystem()
        super.tearDown()
    }

    private func makeSettings(language: InterfaceLanguage = .polish) -> AppSettings {
        let suite = "app.glide.tests.p9-08-\(UUID().uuidString)"
        suites.append(suite)
        let settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!)
        settings.interfaceLanguage = language
        return settings
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-p9-08-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func settle(_ window: NSWindow, milliseconds: Int = 80) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func texts(in window: NSWindow) async throws -> [String] {
        _ = AccessibleTexts.all(in: window)
        try await settle(window, milliseconds: 60)
        return AccessibleTexts.all(in: window)
    }

    private func press(_ label: String, in window: NSWindow, line: UInt = #line) async throws {
        _ = AccessibleTexts.all(in: window)
        try await settle(window, milliseconds: 60)
        var found: NSObject?
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard found == nil, seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? {
                object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
            }
            let role = (read("accessibilityRole") as? NSAccessibility.Role)
                ?? (read("accessibilityRole") as? String).map(NSAccessibility.Role.init)
            if (read("accessibilityLabel") as? String == label || read("accessibilityTitle") as? String == label),
               role != .staticText, role != .group {
                found = object
                return
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            (object as? NSView)?.subviews.forEach(visit)
        }
        window.contentView.map(visit)
        _ = try XCTUnwrap(found, "no control named \(label)", line: line)
            .perform(NSSelectorFromString("accessibilityPerformPress"))
        try await settle(window, milliseconds: 80)
    }

    private func makeController(
        _ settings: AppSettings,
        permissions: MockTicket08Permissions,
        initialPage: OnboardingPage = .screen,
        permissionCard: PermissionCardController? = nil,
        onRelaunchApp: (@MainActor () throws -> Void)? = nil,
        voiceModel: VoiceModelStore? = nil,
        trialVoiceSession: TrialVoiceSession? = nil,
        trialGate: TrialShortcutGate? = nil
    ) -> OnboardingWindowController {
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] })
        keys.usesKeychain = false
        let controller = OnboardingWindowController(
            settings: settings,
            initialPage: initialPage,
            claudeStatus: { ClaudeStatus() },
            permissions: permissions,
            hotKeyName: "⌃⌥Space",
            keys: keys,
            codexStatusProvider: { nil },
            codexAccount: { CodexAccountMark(revision: 0, signedIn: false) },
            permissionCard: permissionCard,
            onRelaunchApp: onRelaunchApp,
            permissionCardOffscreen: true,
            voiceModel: voiceModel,
            trialVoiceSession: trialVoiceSession,
            trialGate: trialGate,
            yieldToPreviousApp: {}
        )
        let window = controller.windowForTesting
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        return controller
    }

    private func makeReadyLocalTrialSession(
        settings: AppSettings,
        onOpenMic: @escaping () -> Void = {},
        onCloseMic: @escaping () -> Void = {}
    ) throws -> (VoiceModelStore, TrialVoiceSession) {
        let root = try makeTempDir()
        let perf = PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false })
        let store = VoiceModelStore(
            selection: .parakeetV3,
            root: root,
            decoder: { @Sendable _, _ in .text("Pokaż komendy") },
            loader: { @Sendable _, _ in { @Sendable _, _ in .text("Pokaż komendy") } },
            downloader: { @Sendable _, _, progress in progress(1.0) },
            isDownloaded: { kind, _ in kind != .appleOnly },
            perf: perf,
            observeMemoryPressure: false
        )
        let env = TrialVoiceEnvironment(
            openMicrophone: { _, _ in
                onOpenMic()
                return StubTrialMic(onClose: onCloseMic)
            },
            makeAppleRecognizer: { _ in StubTrialAppleEngine() },
            makeRecorder: { UtteranceRecorder() },
            transcribeLocal: { _, _ in .text("Pokaż komendy") },
            checkMicrophoneAllowed: { true },
            checkSpeechRecognitionAllowed: { true },
            cancelMicrophoneCheck: {},
            routeRestartDelay: .milliseconds(25)
        )
        let session = TrialVoiceSession(settings: settings, voiceModel: store, environment: env)
        return (store, session)
    }

    // MARK: - Permission Card placement, non-focus, sharingType, 27.2 vs 27.3, auto-close

    func testK1CardPlacementBesideRightLeftAndCornerFallback() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let cardSize = CGSize(width: 282, height: 340)

        let rightResult = PermissionCardPlacement.frame(
            cardSize: cardSize,
            settingsWindowFrame: CGRect(x: 120, y: 200, width: 640, height: 480),
            screens: [screen],
            preferredVisible: screen
        )
        XCTAssertEqual(rightResult.side, .besideRight)
        XCTAssertEqual(rightResult.frame.minX, 120 + 640 + PermissionCardPlacement.gap, accuracy: 0.5)

        let leftResult = PermissionCardPlacement.frame(
            cardSize: cardSize,
            settingsWindowFrame: CGRect(x: 780, y: 200, width: 640, height: 480),
            screens: [screen],
            preferredVisible: screen
        )
        XCTAssertEqual(leftResult.side, .besideLeft)
        XCTAssertEqual(leftResult.frame.maxX, 780 - PermissionCardPlacement.gap, accuracy: 0.5)

        let cornerBusy = PermissionCardPlacement.frame(
            cardSize: cardSize,
            settingsWindowFrame: CGRect(x: 80, y: 80, width: 1280, height: 740),
            screens: [screen],
            preferredVisible: screen
        )
        XCTAssertEqual(cornerBusy.side, .corner)

        let cornerUnknown = PermissionCardPlacement.frame(
            cardSize: cardSize,
            settingsWindowFrame: nil,
            screens: [screen],
            preferredVisible: screen
        )
        XCTAssertEqual(cornerUnknown.side, .corner)
        XCTAssertEqual(cornerUnknown.frame.maxX, screen.maxX - PermissionCardPlacement.screenMargin, accuracy: 0.5)
        XCTAssertEqual(cornerUnknown.frame.maxY, screen.maxY - PermissionCardPlacement.screenMargin, accuracy: 0.5)
    }

    func testK1CardPanelPropertiesNeverStealFocusAndOmitFromRecording() {
        let permissions = MockTicket08Permissions()
        let card = PermissionCardController(
            permissions: permissions,
            offscreen: true,
            confirmDismissDelay: 0.05,
            pollInterval: 0,
            screens: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] },
            preferredVisible: { CGRect(x: 0, y: 0, width: 1440, height: 900) }
        )
        defer { card.close() }

        card.show(kind: .screenRecording, context: .onboarding)
        XCTAssertTrue(card.isOpen)
        XCTAssertFalse(card.panelForTesting.takesKeyboard)
        XCTAssertFalse(card.panelForTesting.canBecomeKey)
        XCTAssertFalse(card.panelForTesting.canBecomeMain)
        XCTAssertEqual(card.panelForTesting.sharingType, .none)
        XCTAssertEqual(card.panelForTesting.level, .floating)
        XCTAssertFalse(card.panelForTesting.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertEqual(card.placementForTesting?.side, .besideRight)
    }

    func testK1Card27_2DragRealAppURLAndPlusEqualWhile27_3IsPlusOnlyAndNeverNamesList() async throws {
        let bundleURL = URL(fileURLWithPath: "/Applications/Hyperglide.app")
        let icon = NSImage(size: NSSize(width: 64, height: 64))
        let item = AppBundleDragSourceView.makeDraggingItem(for: bundleURL, icon: icon, frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        let draggedURL = item.item as? NSURL
        XCTAssertEqual(draggedURL?.path, "/Applications/Hyperglide.app")
        XCTAssertTrue(draggedURL?.isFileURL == true)

        for (language, expectedDrag, expectedPlus27_2, expectedPlus27_3) in [
            (
                InterfaceLanguage.polish,
                "Przeciągnij ikonę na listę.",
                "Albo kliknij „+” pod listą i wybierz Hyperglide w Aplikacjach.",
                "Kliknij „+” pod listą, wybierz Hyperglide w Aplikacjach i kliknij „Otwórz”."
            ),
            (
                InterfaceLanguage.english,
                "Drag this icon onto it.",
                "Or click “+” under the list and choose Hyperglide in Applications.",
                "Click “+” under the list, choose Hyperglide in Applications, and click “Open”."
            ),
        ] {
            _ = makeSettings(language: language)
            let permissions = MockTicket08Permissions()
            let card = PermissionCardController(
                permissions: permissions,
                offscreen: true,
                confirmDismissDelay: 0.05,
                pollInterval: 0
            )
            defer { card.close() }

            permissions.osVersion = .macOS27_2
            card.show(kind: .accessibility, context: .onboarding)
            let shown27_2 = try await texts(in: card.panelForTesting)
            XCTAssertTrue(shown27_2.contains(expectedDrag), "\(language) 27.2 missing drag: \(shown27_2)")
            XCTAssertTrue(shown27_2.contains(expectedPlus27_2), "\(language) 27.2 missing equal +: \(shown27_2)")
            for forbidden in ["Nagrywanie ekranu", "Dostępność", "Screen Recording", "Accessibility", "System & App Protection Override"] {
                XCTAssertFalse(shown27_2.contains { $0.contains(forbidden) }, "Card must never name list: \(forbidden)")
            }

            permissions.osVersion = .macOS27_3
            card.show(kind: .accessibility, context: .onboarding)
            let shown27_3 = try await texts(in: card.panelForTesting)
            XCTAssertFalse(shown27_3.contains(expectedDrag), "\(language) 27.3 must not show drag")
            XCTAssertTrue(shown27_3.contains(expectedPlus27_3), "\(language) 27.3 missing + only: \(shown27_3)")
            for forbidden in ["Nagrywanie ekranu", "Dostępność", "Screen Recording", "Accessibility", "System & App Protection Override"] {
                XCTAssertFalse(shown27_3.contains { $0.contains(forbidden) }, "Card 27.3 must never name list: \(forbidden)")
            }
        }
    }

    func testK1CardAutoClosesOnMacOSConfirmationAndClosesManually() async throws {
        _ = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        let card = PermissionCardController(
            permissions: permissions,
            offscreen: true,
            confirmDismissDelay: 0.05,
            pollInterval: 0
        )
        var closeEvents: [(PermissionKind, Bool)] = []
        card.onClose = { closeEvents.append(($0, $1)) }

        card.show(kind: .accessibility, context: .onboarding)
        XCTAssertTrue(card.isOpen)
        XCTAssertFalse(card.model.isConfirmed)

        card.close()
        XCTAssertFalse(card.isOpen)
        XCTAssertEqual(closeEvents.count, 1)
        XCTAssertEqual(closeEvents[0].0, .accessibility)
        XCTAssertFalse(closeEvents[0].1)

        card.show(kind: .accessibility, context: .onboarding)
        permissions.states[.accessibility] = .granted
        card.refreshNow()
        XCTAssertTrue(card.model.isConfirmed)
        for _ in 0..<25 where card.isOpen {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(card.isOpen)
        XCTAssertEqual(closeEvents.count, 2)
        XCTAssertTrue(closeEvents[1].1)
    }

    private func makeTempAppBundle(bundleID: String = "app.hyperglide.mac") throws -> URL {
        let dir = try makeTempDir()
        let appURL = dir.appendingPathComponent("Hyperglide.app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleName": "Hyperglide"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return appURL
    }

    func testK1PermissionsManagerEnvironmentInjectionFor27_2And27_3() throws {
        var opened: [URL] = []
        var screenGranted = false
        let axGranted = true
        var osVersion = PermissionOSVersion.macOS27_2
        var relaunchEvents: [String] = []
        let bundleURL = try makeTempAppBundle(bundleID: "app.hyperglide.mac")

        let manager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { osVersion },
            screenRecordingGranted: { screenGranted },
            accessibilityGranted: { axGranted },
            openURL: { opened.append($0); return true },
            settingsWindowFrame: { CGRect(x: 10, y: 20, width: 640, height: 480) },
            isSystemSettingsRunning: { true },
            appBundleURL: { bundleURL },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            startRelaunch: { relaunchEvents.append("start:\($0.lastPathComponent)") },
            terminateApp: { relaunchEvents.append("terminate") }
        ))

        XCTAssertEqual(manager.accessStatus(.screenRecording), PermissionAccessStatus.denied)
        XCTAssertEqual(manager.accessStatus(.accessibility), PermissionAccessStatus.granted)
        XCTAssertEqual(manager.osVersion, PermissionOSVersion.macOS27_2)
        XCTAssertEqual(manager.settingsWindowFrame(), CGRect(x: 10, y: 20, width: 640, height: 480))

        osVersion = .macOS27_3
        screenGranted = true
        XCTAssertEqual(manager.accessStatus(.screenRecording), PermissionAccessStatus.granted)
        XCTAssertEqual(manager.accessStatus(.accessibility), PermissionAccessStatus.grantedUnknownScope)

        manager.openSystemSettings(.accessibility)
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened[0].absoluteString.contains("Privacy_Accessibility"))

        try manager.relaunchApp()
        XCTAssertEqual(relaunchEvents, ["start:Hyperglide.app", "terminate"])
    }

    // MARK: - Screen & Clicking onboarding steps, relaunch, 27.3 unknown scope

    func testK2ScreenStepAllStatesAndRelaunchFlow() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        let controller = makeController(settings, permissions: permissions, initialPage: .screen)
        let window = controller.windowForTesting
        var clock: TimeInterval = 100
        controller.pagerForTesting.now = { clock }
        defer { window.close() }

        var shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Mogę widzieć ekran?"), "\(shown)")
        XCTAssertTrue(shown.contains("Z tą zgodą"), "\(shown)")
        XCTAssertTrue(shown.contains("Bez niej"), "\(shown)")
        XCTAssertTrue(shown.contains("Odpowiadam na pytania o to, co masz przed sobą. Na polecenie zapiszę zrzut na Półce."), "\(shown)")
        XCTAssertTrue(shown.contains("Otwórz Ustawienia"), "\(shown)")
        XCTAssertTrue(shown.contains("Pomiń"), "\(shown)")

        clock += 0.5
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertEqual(settings.onboardingStep, .screen)
        XCTAssertEqual(permissions.openedSettings, [.screenRecording])
        XCTAssertTrue(controller.permissionCardForTesting.isOpen)
        shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Ustawienia systemowe są otwarte"), "\(shown)")
        XCTAssertTrue(shown.contains { $0.contains("macOS może poprosić o ponowne otwarcie Hyperglide") }, "\(shown)")

        controller.permissionCardForTesting.close()
        try await settle(window)
        shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("macOS jeszcze nie potwierdza zgody"), "\(shown)")
        XCTAssertTrue(shown.contains("Otwórz Hyperglide ponownie"), "\(shown)")
        XCTAssertTrue(shown.contains("Wróć do Ustawień"), "\(shown)")
        XCTAssertFalse(shown.contains("Widzę ekran"), "closing card without macOS grant must never claim success")

        try await press("Otwórz Hyperglide ponownie", in: window)
        XCTAssertTrue(settings.onboardingScreenRelaunchAttempted)
        XCTAssertEqual(settings.onboardingStep, .screen)
        XCTAssertEqual(permissions.relaunchCount, 1)

        let reopenedDenied = makeController(settings, permissions: permissions, initialPage: .screen)
        defer { reopenedDenied.windowForTesting.close() }
        shown = try await texts(in: reopenedDenied.windowForTesting)
        XCTAssertTrue(shown.contains("Nadal nie widzę ekranu"), "\(shown)")
        XCTAssertTrue(shown.contains("Wróć do Ustawień"), "\(shown)")

        permissions.states[.screenRecording] = .granted
        let reopenedGranted = makeController(settings, permissions: permissions, initialPage: .screen)
        defer { reopenedGranted.windowForTesting.close() }
        XCTAssertFalse(settings.onboardingScreenRelaunchAttempted)
        shown = try await texts(in: reopenedGranted.windowForTesting)
        XCTAssertTrue(shown.contains("Widzę ekran"), "\(shown)")
        XCTAssertTrue(shown.contains("Jestem z powrotem. macOS potwierdził zgodę."), "\(shown)")
        XCTAssertTrue(shown.contains("Dalej"), "\(shown)")
        XCTAssertFalse(shown.contains("Pomiń"), "\(shown)")
    }

    func testK2ClickingStepAllStates27_2And27_3UnknownScopeAndSettingsRow() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        permissions.osVersion = .macOS27_3
        let controller = makeController(settings, permissions: permissions, initialPage: .clicking)
        let window = controller.windowForTesting
        var clock: TimeInterval = 100
        controller.pagerForTesting.now = { clock }
        defer { window.close() }

        var shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Mogę klikać i pisać za Ciebie?"), "\(shown)")
        XCTAssertTrue(shown.contains("Z tą zgodą"), "\(shown)")
        XCTAssertTrue(shown.contains("Bez niej"), "\(shown)")
        XCTAssertTrue(shown.contains("Otwórz Ustawienia"), "\(shown)")

        clock += 0.5
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertEqual(permissions.openedSettings, [.accessibility])
        XCTAssertTrue(controller.permissionCardForTesting.isOpen)
        shown = try await texts(in: window)
        XCTAssertTrue(shown.contains { $0.contains("ostrzeżenia i zapyta, które aplikacje mogę obsługiwać") }, "\(shown)")

        controller.permissionCardForTesting.close()
        try await settle(window)
        shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("macOS jeszcze nie potwierdza zgody"), "\(shown)")
        XCTAssertTrue(shown.contains("Wróć do Ustawień"), "\(shown)")

        permissions.states[.accessibility] = .granted
        controller.refreshPermissionsForTesting()
        try await settle(window)
        shown = try await texts(in: window)
        XCTAssertTrue(shown.contains("Mogę klikać i pisać"), "\(shown)")
        XCTAssertTrue(
            shown.contains("macOS mógł zezwolić tylko na wybrane aplikacje. Jeśli gdzieś nie zadziała, tu to zmienisz."),
            "27.3 must show exact unknown-scope spec text: \(shown)"
        )
        XCTAssertTrue(shown.contains("Dalej"), "\(shown)")
        XCTAssertFalse(shown.contains("Pomiń"), "\(shown)")

        var openedCardKinds: [PermissionKind] = []
        let settingsWin = SettingsWindowController(
            settings: settings,
            permissions: permissions,
            onOpenPermissionCard: { openedCardKinds.append($0) },
            autosavesFrame: false
        )
        settingsWin.windowForTesting.alphaValue = 0
        settingsWin.windowForTesting.ignoresMouseEvents = true
        defer { settingsWin.forceCloseForTesting() }
        settingsWin.selectSection(.permissions)
        let settingsTexts = try await texts(in: settingsWin.windowForTesting)
        XCTAssertTrue(
            settingsTexts.contains("macOS mógł zezwolić tylko na wybrane aplikacje. Jeśli gdzieś nie zadziała, tu to zmienisz."),
            "Settings > Uprawnienia missing 27.3 note: \(settingsTexts)"
        )
    }

    // MARK: - Every row of "Gdy brakuje zgody macOS" table, bar notice, daily snooze, never resume

    func testK3MissingScreenPermissionTableRows() async throws {
        let settings = makeSettings(language: .polish)

        let textNote = try await NoteCapture.read(
            .text,
            settings: settings,
            hasScreenPermission: { false }
        )
        XCTAssertEqual(textNote.quote, "")

        do {
            _ = try await NoteCapture.read(
                .screen,
                settings: settings,
                hasScreenPermission: { false },
                screenTarget: { (1, .unknown) }
            )
            XCTFail("Expected PermissionMissingError(.screenRecording)")
        } catch let error as PermissionMissingError {
            XCTAssertEqual(error.requirement, .screenRecording)
        }

        settings.screenshotPolicy = .never
        do {
            _ = try await NoteCapture.read(.screen, settings: settings, hasScreenPermission: { false })
            XCTFail("Expected NoteError.disabled")
        } catch NoteError.disabled {}

        let neverObs = ScreenObservation(appName: "Notes", pid: 100, canvas: .unknown,
                                         elements: [], accessibilityAvailable: true, screenRecordingAvailable: false)
        let neverSession = FakeSession()
        let neverUI = RecordingAgentUI()
        let neverAgent = AgentController(
            session: neverSession,
            perception: FakePerception(observation: neverObs),
            executor: ActionExecutor(resolver: StaticResolver(), overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false),
            ui: neverUI,
            settings: { AgentSettings(model: "sonnet", screenshotPolicy: .never, aiActivated: true) }
        )
        neverAgent.submit("co to jest?", source: .typed)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(neverSession.sent.count, 1)
        XCTAssertTrue(neverUI.missingPermissions.isEmpty)
        neverAgent.stop()

        let autoObs = ScreenObservation(appName: "Notes", pid: 100, canvas: .unknown,
                                        elements: [UIElementInfo(id: 1, role: "AXButton", label: "OK", frame: CGRect(x: 10, y: 10, width: 40, height: 20))],
                                        accessibilityAvailable: true, screenRecordingAvailable: false)
        let autoSession = FakeSession()
        let autoUI = RecordingAgentUI()
        let autoAgent = AgentController(
            session: autoSession,
            perception: FakePerception(observation: autoObs),
            executor: ActionExecutor(resolver: StaticResolver(), overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false),
            ui: autoUI,
            settings: { AgentSettings(model: "sonnet", screenshotPolicy: .auto, aiActivated: true) }
        )
        autoAgent.submit("Co jest na ekranie?", source: .typed)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(autoSession.sent.count, 1, "AI conversation without explicit screenshot runs normally")
        XCTAssertTrue(autoUI.missingPermissions.isEmpty)
        autoSession.reply("look screenshot\n")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(autoSession.sent.count, 1, "Must not send a second turn when screenshot permission is off")
        XCTAssertEqual(autoUI.missingPermissions.count, 1)
        XCTAssertEqual(autoUI.missingPermissions[0].0, .screenRecording)
        XCTAssertEqual(autoUI.missingPermissions[0].1, "Co jest na ekranie?")

        let alwaysSession = FakeSession()
        let alwaysUI = RecordingAgentUI()
        let alwaysAgent = AgentController(
            session: alwaysSession,
            perception: FakePerception(observation: autoObs),
            executor: ActionExecutor(resolver: StaticResolver(), overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false),
            ui: alwaysUI,
            settings: { AgentSettings(model: "sonnet", screenshotPolicy: .always, aiActivated: true) }
        )
        alwaysAgent.submit("Opisz okno", source: .typed)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(alwaysSession.sent.count, 0)
        XCTAssertEqual(alwaysUI.missingPermissions.count, 1)
        XCTAssertEqual(alwaysUI.missingPermissions[0].0, .screenRecording)
        XCTAssertEqual(alwaysUI.missingPermissions[0].1, "Opisz okno")
    }

    func testK3MissingClickingPermissionTableRows() async throws {
        let settings = makeSettings(language: .polish)

        let noAxObs = ScreenObservation(appName: "Notes", pid: 200, canvas: .unknown,
                                        elements: [], accessibilityAvailable: false, screenRecordingAvailable: true)
        let session = FakeSession()
        let ui = RecordingAgentUI()
        let resolver = StaticResolver()
        let executor = ActionExecutor(resolver: resolver, overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false)
        var clickFired = false
        var keyFired = false
        var typeFired = false
        var openedTargets: [String] = []
        var env = ActuationConsentEnvironment.live
        env.isAccessibilityTrusted = { false }
        env.isAppControlDenied = { _ in false }
        env.frontmostApp = { (pid: 200, name: "Notes", bundleID: "com.apple.Notes") }
        executor.consentEnvironmentForTesting = env
        executor.inputHooksForTesting = ActuationInputHooks(
            click: { _, _, _, _ in clickFired = true },
            type: { _ in typeFired = true },
            press: { _ in keyFired = true },
            openTarget: { target, _ in openedTargets.append(target); return AppLauncher.OpenResult(message: "opened \(target)", notFrontmost: nil, pid: 300) }
        )

        let agent = AgentController(
            session: session,
            perception: FakePerception(observation: noAxObs),
            executor: executor,
            ui: ui,
            settings: { AgentSettings(model: "sonnet", screenshotPolicy: .auto, aiActivated: true) }
        )
        agent.submit("Wytłumacz mi to", source: .typed)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertTrue(ui.missingPermissions.isEmpty)

        session.reply("open \"Safari\"\ndone\n")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(openedTargets, ["Safari"])
        XCTAssertTrue(ui.missingPermissions.isEmpty)
        agent.stop()

        let del = RecordingExecutorDelegate()
        executor.delegate = del
        for action in [
            Action.click(.point(CGPoint(x: 100, y: 100)), button: .left, count: 1, modifiers: []),
            Action.type("hello"),
            Action.key([KeyCombo(modifiers: [], key: "return")]),
            Action.scroll(nil, dx: 0, dy: -3),
        ] {
            del.missingPermissions.removeAll()
            _ = executor.takeFeedback()
            executor.enqueue(action)
            await executor.drain()
            XCTAssertEqual(del.missingPermissions, [.accessibility(appName: nil)], "Expected stop for \(action)")
        }
        XCTAssertFalse(clickFired)
        XCTAssertFalse(keyFired)
        XCTAssertFalse(typeFired)

        let t3Env = StubT3Env()
        t3Env.hasAccessibilityPermission = false
        let openResult = try await T3VoiceAction.open(draft: nil, environment: t3Env)
        XCTAssertFalse(openResult.isEmpty)
        XCTAssertEqual(t3Env.openedCount, 1)

        do {
            _ = try await T3VoiceAction.open(draft: "Cześć", environment: t3Env)
            XCTFail("Expected PermissionMissingError for T3 draft without Accessibility")
        } catch let error as PermissionMissingError {
            XCTAssertEqual(error.requirement, .accessibility(appName: nil))
        }

        do {
            _ = try await NoteCapture.read(.selection, settings: settings, hasAccessibilityPermission: { false })
            XCTFail("Expected PermissionMissingError for selection without Accessibility")
        } catch let error as PermissionMissingError {
            XCTAssertEqual(error.requirement, .accessibility(appName: nil))
        }

        var fieldEnv = FieldPasteEnvironment()
        fieldEnv.hasAccessibilityPermission = { false }
        let target = CommandTarget(pid: 200, bundleID: "com.apple.Notes", windowNumber: 1, element: nil, t3: nil)
        do {
            try await FieldPaste.settle(target, for: .text("abc"), environment: fieldEnv)
            XCTFail("Expected PermissionMissingError for FieldPaste without Accessibility")
        } catch let error as PermissionMissingError {
            XCTAssertEqual(error.requirement, .accessibility(appName: nil))
        }

        var routerMissing: [(PermissionRequirement, String?)] = []
        var restoredDrafts: [String] = []
        let router = LocalCommandRouter(
            settings: settings,
            hideBar: {},
            openSettings: {},
            clearDrawings: {},
            setRecording: { _ in },
            setConversation: { _ in },
            feedback: { _, _ in },
            onMissingPermission: { routerMissing.append(($0, $1)) },
            actions: LocalCommandActions(
                openT3: { _, _ in throw PermissionMissingError(.accessibility(appName: nil)) },
                screenStudio: { _, _ in "" },
                note: { _, _ in throw PermissionMissingError(.screenRecording) }
            )
        )
        XCTAssertTrue(router.handle("Zapisz ekran na półce", agentBusy: false, preserveDraft: { restoredDrafts.append($0) }))
        await router.currentTask?.value
        XCTAssertEqual(routerMissing.count, 1)
        XCTAssertEqual(routerMissing[0].0, .screenRecording)
        XCTAssertEqual(routerMissing[0].1, "Zapisz ekran na półce")
        XCTAssertEqual(restoredDrafts, ["Zapisz ekran na półce"])
    }

    func testK3BarNoticePreservesCommandDailySnoozeAndNeverResumes() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        var currentDate = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 10, minute: 0))!
        let reminders = PermissionReminderPolicy(settings: settings, now: { currentDate })
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let card = PermissionCardController(permissions: permissions, offscreen: true, confirmDismissDelay: 0.05, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(permissions: permissions, reminders: reminders, panel: panel, card: card)
        panel.onPermissionPrimaryAction = { coordinator.performPrimaryAction(for: $0) }
        panel.onPermissionNotNow = { coordinator.notNow(for: $0) }
        defer { card.close() }

        coordinator.handle(.screenRecording, instruction: "Co jest na ekranie?")
        XCTAssertEqual(panel.model.input, "Co jest na ekranie?")
        XCTAssertEqual(panel.model.permissionNotice?.showsActions, true)
        XCTAssertFalse(card.isOpen, "Card must not open automatically on stop")
        XCTAssertTrue(permissions.openedSettings.isEmpty)

        panel.model.onPermissionNotNow(.screenRecording)
        XCTAssertNil(panel.model.permissionNotice)
        XCTAssertTrue(reminders.isSnoozed(PermissionKind.screenRecording))
        XCTAssertFalse(reminders.isSnoozed(PermissionKind.accessibility), "Snoozing screen must not snooze clicking")

        coordinator.handle(.screenRecording, instruction: "Zapisz ekran na półce")
        XCTAssertEqual(panel.model.permissionNotice?.showsActions, false)
        XCTAssertFalse(card.isOpen)

        coordinator.handle(.accessibility(appName: nil), instruction: "Kliknij Zapisz")
        XCTAssertEqual(panel.model.permissionNotice?.showsActions, true)

        currentDate = Calendar.current.date(byAdding: .day, value: 1, to: currentDate)!
        XCTAssertFalse(reminders.isSnoozed(PermissionKind.screenRecording))
        coordinator.handle(.screenRecording, instruction: "Co jest na ekranie?")
        XCTAssertEqual(panel.model.permissionNotice?.showsActions, true)

        final class SubmitSpy: PanelDelegate {
            var count = 0
            func panelSubmitted(_ text: String) { count += 1 }
            func panelRequestedStop() {}
            func panelToggledVoice() {}
            func panelCancelledVoice() {}
            func panelRequestedSettings() {}
            func panelRequestedAISetup() {}
            func panelRequestedAISetup(target: SettingsAITarget) {}
            func panelSelectedModel(_ modelID: String) {}
            func panelRequestedNewConversation() {}
        }
        let spy = SubmitSpy()
        panel.delegate = spy
        let activeNotice = try XCTUnwrap(panel.model.permissionNotice)
        panel.model.onPermissionPrimaryAction(activeNotice)
        XCTAssertEqual(permissions.openedSettings, [.screenRecording])
        XCTAssertTrue(card.isOpen)
        permissions.states[.screenRecording] = .granted
        card.refreshNow()
        for _ in 0..<25 where card.isOpen {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(card.isOpen)
        XCTAssertEqual(spy.count, 0, "Nothing may resume the stopped command automatically")
        XCTAssertEqual(panel.model.input, "Co jest na ekranie?", "Preserved command remains for the user")
    }

    // MARK: - Per-app AXError.apiDisabled ONLY on macOS 27.3+, never on <= 27.2 or deleted bundle

    func testK4AXErrorClassificationOnlyTreatsAPIDisabledAsDenialOn27_3WithExistingBundle() {
        // On macOS 27.0.1 and 27.2, apiDisabled is NEVER per-app denial.
        XCTAssertFalse(ActuationAX.isAppControlDeniedError(.apiDisabled, osVersion: .macOS27_0_1, appBundleExists: true))
        XCTAssertFalse(ActuationAX.isAppControlDeniedError(.apiDisabled, osVersion: .macOS27_2, appBundleExists: true))

        // On macOS 27.3 with a deleted bundle (e.g. helper from temp installer dir), NOT per-app denial.
        XCTAssertFalse(ActuationAX.isAppControlDeniedError(.apiDisabled, osVersion: .macOS27_3, appBundleExists: false))

        // On macOS 27.3 with an existing bundle, ONLY .apiDisabled is per-app denial.
        XCTAssertTrue(ActuationAX.isAppControlDeniedError(.apiDisabled, osVersion: .macOS27_3, appBundleExists: true))
        for transient: AXError in [
            .success, .failure, .illegalArgument, .invalidUIElement, .cannotComplete,
            .attributeUnsupported, .actionUnsupported, .noValue, .notImplemented,
        ] {
            XCTAssertFalse(
                ActuationAX.isAppControlDeniedError(transient, osVersion: .macOS27_3, appBundleExists: true),
                "Transient \(transient) must not be treated as denial"
            )
        }
    }

    func testB1APIDisabledOn27_0_1And27_2NeverStopsTaskAndContinuesLegacyPath() async throws {
        let settings = makeSettings(language: .polish)
        let helperPID: pid_t = 555

        for version in [PermissionOSVersion.macOS27_0_1, .macOS27_2] {
            let obs = ScreenObservation(
                appName: "Paste Helper",
                bundleID: "com.example.paste-helper",
                pid: helperPID,
                canvas: .unknown,
                elements: [],
                accessibilityAvailable: true,
                screenRecordingAvailable: true,
                accessibilityDeniedForApp: nil
            )
            let resolver = StaticResolver()
            resolver.lastObservation = obs
            let executor = ActionExecutor(resolver: resolver, overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false)

            var clickedPoints: [CGPoint] = []
            var probeCalls = 0
            var env = ActuationConsentEnvironment.live
            env.osVersion = { version }
            env.isAccessibilityTrusted = { true }
            env.isAppControlDenied = { _ in
                probeCalls += 1
                return true // Even if raw AX returned apiDisabled, <= 27.2 must ignore it!
            }
            env.frontmostApp = { (pid: helperPID, name: "Paste Helper", bundleID: "com.example.paste-helper") }
            env.windowOwners = { _ in [helperPID] }
            env.hitElement = { _ in nil }
            executor.consentEnvironmentForTesting = env
            executor.inputHooksForTesting = ActuationInputHooks(
                moveMouse: { _, _ in },
                click: { pt, _, _, _ in clickedPoints.append(pt) }
            )

            let session = FakeSession()
            let ui = RecordingAgentUI()
            let agent = AgentController(
                session: session,
                perception: FakePerception(observation: obs),
                executor: executor,
                ui: ui,
                settings: { AgentSettings(model: "sonnet", screenshotPolicy: .auto, aiActivated: true) }
            )

            agent.submit("Kliknij przycisk", source: .typed)
            try await Task.sleep(for: .milliseconds(80))
            session.reply("click @200,300\ndone\n")
            for _ in 0..<25 where clickedPoints.isEmpty {
                try await Task.sleep(for: .milliseconds(25))
            }

            XCTAssertTrue(ui.missingPermissions.isEmpty, "macOS \(version) must NEVER stop for apiDisabled")
            XCTAssertEqual(clickedPoints.count, 1, "macOS \(version) must proceed down the legacy coordinate-click path")
            XCTAssertEqual(probeCalls, 0, "macOS \(version) must do zero per-app AX probes")
            agent.stop()

            // FieldPaste and T3VoiceAction must also ignore apiDisabled on <= 27.2!
            let t3Env = StubT3Env()
            t3Env.osVersion = version
            t3Env.hasAccessibilityPermission = true
            t3Env.deniedPIDs = [t3Env.launchPID]
            let t3Msg = try await T3VoiceAction.open(draft: "Cześć", environment: t3Env)
            XCTAssertFalse(t3Msg.isEmpty, "T3VoiceAction on \(version) must not fail with per-app denial")
        }
    }

    func testK4PerAppAPIDisabledStopsTaskNamingAppAndBlocksCoordinateOrKeyFallbackOn27_3() async throws {
        let settings = makeSettings(language: .polish)
        let deniedPID: pid_t = 777
        let obs = ScreenObservation(
            appName: "Mail",
            bundleID: "com.apple.mail",
            pid: deniedPID,
            canvas: .unknown,
            elements: [],
            accessibilityAvailable: true,
            screenRecordingAvailable: true,
            accessibilityDeniedForApp: "Mail"
        )
        let resolver = StaticResolver()
        resolver.lastObservation = obs
        let executor = ActionExecutor(resolver: resolver, overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false)

        var anyInputFired = false
        var env = ActuationConsentEnvironment.live
        env.osVersion = { .macOS27_3 }
        env.isAccessibilityTrusted = { true }
        env.isAppControlDenied = { $0 == deniedPID }
        env.frontmostApp = { (pid: deniedPID, name: "Mail", bundleID: "com.apple.mail") }
        env.windowOwners = { _ in [deniedPID] }
        env.hitElement = { _ in nil }
        executor.consentEnvironmentForTesting = env
        executor.inputHooksForTesting = ActuationInputHooks(
            moveMouse: { _, _ in anyInputFired = true },
            click: { _, _, _, _ in anyInputFired = true },
            drag: { _, _, _, _ in anyInputFired = true },
            scroll: { _, _, _ in anyInputFired = true },
            type: { _ in anyInputFired = true },
            press: { _ in anyInputFired = true }
        )

        let session = FakeSession()
        let ui = RecordingAgentUI()
        let agent = AgentController(
            session: session,
            perception: FakePerception(observation: obs),
            executor: executor,
            ui: ui,
            settings: { AgentSettings(model: "sonnet", screenshotPolicy: .auto, aiActivated: true) }
        )

        agent.submit("Wyślij maila", source: .typed)
        try await Task.sleep(for: .milliseconds(80))
        session.reply("click @200,300\ntype \"Cześć\"\nkey cmd+v\n")
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertFalse(anyInputFired, "Agent must never try coordinate click, typing, or paste in a denied app")
        XCTAssertEqual(ui.missingPermissions.count, 1)
        XCTAssertEqual(ui.missingPermissions[0].0, .accessibility(appName: "Mail"))
        XCTAssertEqual(ui.missingPermissions[0].1, "Wyślij maila")
        XCTAssertEqual(agent.phase, AgentPhase.idle, "Task must stop immediately without retrying")
        XCTAssertEqual(MissingPermissionCopy.message(for: .accessibility(appName: "Mail")),
                       "macOS nie pozwala sterować aplikacją Mail.")

        let allowedPID: pid_t = 888
        env.frontmostApp = { (pid: allowedPID, name: "Notes", bundleID: "com.apple.Notes") }
        env.isAppControlDenied = { _ in false }
        executor.consentEnvironmentForTesting = env
        let del = RecordingExecutorDelegate()
        executor.delegate = del
        executor.enqueue(.click(.element(999), button: .left, count: 1, modifiers: []))
        await executor.drain()
        XCTAssertTrue(del.missingPermissions.isEmpty)
        XCTAssertEqual(del.failed.count, 1)
    }

    // MARK: - Regressions

    func testW1PerAppDenialOn27_3OpensSystemSettingsOnlyWithoutPermissionCard() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        permissions.osVersion = .macOS27_3
        permissions.states[.accessibility] = .granted
        XCTAssertEqual(permissions.accessStatus(.accessibility), .grantedUnknownScope)

        let panel = CommandPanelController(settings: settings, offscreen: true)
        let card = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: permissions,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card
        )
        panel.onPermissionPrimaryAction = { coordinator.performPrimaryAction(for: $0) }
        panel.onPermissionNotNow = { coordinator.notNow(for: $0) }
        defer { card.close() }

        coordinator.handle(.accessibility(appName: "Mail"), instruction: "Wyślij maila")
        let notice = try XCTUnwrap(panel.model.permissionNotice)
        XCTAssertEqual(notice.message, "macOS nie pozwala sterować aplikacją Mail.")
        XCTAssertEqual(notice.primaryAction, .openSystemSettingsOnly)
        XCTAssertEqual(L10n.tr(notice.primaryButtonTitleKey, language: .polish), "Otwórz Ustawienia systemowe")
        XCTAssertEqual(L10n.tr(notice.primaryButtonTitleKey, language: .english), "Open System Settings")

        // Clicking primary button opens System Settings ONLY — NEVER opens the Permission Card!
        panel.model.onPermissionPrimaryAction(notice)
        XCTAssertEqual(permissions.openedSettings, [.accessibility])
        XCTAssertFalse(card.isOpen, "Per-app denial on 27.3 must NEVER open the Permission Card")
        XCTAssertFalse(card.model.isConfirmed, "Card must never falsely confirm per-app scope")

        // Calling openSettingsWithCard or onboarding openPermissionSettings while .grantedUnknownScope also opens no card!
        coordinator.openSettingsWithCard(.accessibility)
        XCTAssertFalse(card.isOpen)

        let wizard = makeController(settings, permissions: permissions, initialPage: .clicking, permissionCard: card)
        defer { wizard.windowForTesting.close() }
        wizard.openPermissionSettings(.accessibility)
        XCTAssertFalse(card.isOpen)
    }

    func testW2PermissionCardAutoClosesOnWindowGoneProcessExitSleepAnd10MinTimeoutWithZeroIdleTimers() {
        let permissions = MockTicket08Permissions()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let wsCenter = NotificationCenter()
        let screenA = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screenB = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        var mouseScreen = screenA

        let card = PermissionCardController(
            permissions: permissions,
            offscreen: true,
            confirmDismissDelay: 0.05,
            pollInterval: PermissionCardController.defaultPollInterval,
            maxLifetime: 600,
            now: { currentTime },
            workspaceNotificationCenter: wsCenter,
            screens: { [screenA, screenB] },
            preferredVisible: { mouseScreen }
        )
        defer { card.close() }

        // Default poll interval >= 1 s; zero timers before opening; NOT on all Spaces.
        XCTAssertGreaterThanOrEqual(card.pollInterval, 1.0)
        XCTAssertFalse(card.hasActiveTimersForTesting)
        XCTAssertFalse(card.panelForTesting.collectionBehavior.contains(.canJoinAllSpaces))

        // 1. Disappearing System Settings window while process stays running waits 15 s (Space switch / minimize),
        // resets if the window returns, never jumps screens while missing, and closes once 15 s elapse.
        permissions.mockSettingsFrame = CGRect(x: 120, y: 200, width: 640, height: 480)
        card.show(kind: .screenRecording, context: .standalone)
        XCTAssertTrue(card.isOpen)
        XCTAssertTrue(card.hasActiveTimersForTesting)
        let frameBesideSettings = card.placementForTesting?.frame

        mouseScreen = screenB
        permissions.mockSettingsFrame = nil
        card.refreshNow() // t = 0 s missing -> stays open, keeps placement (no jump to screenB!)
        XCTAssertTrue(card.isOpen)
        XCTAssertEqual(card.placementForTesting?.frame, frameBesideSettings)

        currentTime = currentTime.addingTimeInterval(14)
        card.refreshNow() // t = 14 s missing while Settings still running -> still open!
        XCTAssertTrue(card.isOpen)
        XCTAssertEqual(card.placementForTesting?.frame, frameBesideSettings)

        // Window returns (user switched back to Settings Space): grace timer resets.
        permissions.mockSettingsFrame = CGRect(x: 120, y: 200, width: 640, height: 480)
        card.refreshNow()
        XCTAssertTrue(card.isOpen)

        permissions.mockSettingsFrame = nil
        card.refreshNow() // starts fresh 15 s grace window
        currentTime = currentTime.addingTimeInterval(14)
        card.refreshNow()
        XCTAssertTrue(card.isOpen)
        currentTime = currentTime.addingTimeInterval(1)
        card.refreshNow() // 15 s elapsed -> auto-closes & stops all timers!
        XCTAssertFalse(card.isOpen)
        XCTAssertFalse(card.hasActiveTimersForTesting, "Zero timers when card is hidden")

        // 2. System Settings process termination notification closes card immediately.
        permissions.mockSettingsFrame = CGRect(x: 120, y: 200, width: 640, height: 480)
        card.show(kind: .screenRecording, context: .standalone)
        XCTAssertTrue(card.isOpen)
        wsCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            userInfo: ["bundleIdentifier": SystemSettingsWindowLocator.bundleID]
        )
        XCTAssertFalse(card.isOpen)
        XCTAssertFalse(card.hasActiveTimersForTesting)

        // 3. System Settings not running detected on refresh closes card.
        permissions.mockSettingsRunning = true
        card.show(kind: .screenRecording, context: .standalone)
        permissions.mockSettingsRunning = false
        card.refreshNow()
        XCTAssertFalse(card.isOpen)

        // 4. Mac sleep notification closes card.
        permissions.mockSettingsRunning = true
        card.show(kind: .screenRecording, context: .standalone)
        wsCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(card.isOpen)

        // 5. Hard 10-minute (600 s) max lifetime closes card even if Settings stays open.
        card.show(kind: .screenRecording, context: .standalone)
        currentTime = currentTime.addingTimeInterval(599)
        card.refreshNow()
        XCTAssertTrue(card.isOpen)
        currentTime = currentTime.addingTimeInterval(2)
        card.refreshNow()
        XCTAssertFalse(card.isOpen)
        XCTAssertFalse(card.hasActiveTimersForTesting)
    }

    func testW3StandaloneScreenPermissionOffersReopenAndNeutralCopyInBarCardAndSettings() async throws {
        struct Expect {
            var language: InterfaceLanguage
            var cardHint: String
            var cardButton: String
            var barMessage: String
            var barQuiet: String
            var barReopen: String
            var barTurnOn: String
            var barNotNow: String
        }
        let cases: [Expect] = [
            Expect(
                language: .polish,
                cardHint: "Jeśli zgoda jest już włączona, otwórz Hyperglide ponownie.",
                cardButton: "Otwórz Hyperglide ponownie",
                barMessage: "Nie widzę ekranu. Jeśli zgoda jest już włączona, otwórz Hyperglide ponownie.",
                barQuiet: "Zatrzymane: nie widzę ekranu. Jeśli zgoda jest już włączona, otwórz Hyperglide ponownie.",
                barReopen: "Otwórz ponownie",
                barTurnOn: "Włącz zgodę",
                barNotNow: "Nie teraz"
            ),
            Expect(
                language: .english,
                cardHint: "If access is already on, reopen Hyperglide.",
                cardButton: "Reopen Hyperglide",
                barMessage: "I can't see the screen. If you already turned it on, reopen Hyperglide.",
                barQuiet: "Stopped: I can't see the screen. If you already turned it on, reopen Hyperglide.",
                barReopen: "Reopen",
                barTurnOn: "Turn on",
                barNotNow: "Not now"
            ),
        ]

        for item in cases {
            let settings = makeSettings(language: item.language)
            let permissions = MockTicket08Permissions()
            let relaunchState = ScreenPermissionRelaunchState()
            let panel = CommandPanelController(settings: settings, offscreen: true)
            let card = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
            let coordinator = MissingPermissionCoordinator(
                permissions: permissions,
                reminders: PermissionReminderPolicy(settings: settings),
                panel: panel,
                card: card,
                screenRelaunchState: relaunchState
            )
            panel.onPermissionPrimaryAction = { coordinator.performPrimaryAction(for: $0) }
            panel.onPermissionSecondaryAction = { coordinator.performSecondaryAction(for: $0) }
            panel.onPermissionNotNow = { coordinator.notNow(for: $0) }
            defer { card.close() }

            // 1. Trigger missing Screen Recording in bar -> Turn on opens standalone card.
            coordinator.handle(.screenRecording, instruction: "Test")
            let initialNotice = try XCTUnwrap(panel.model.permissionNotice)
            XCTAssertNil(initialNotice.secondaryAction)
            panel.model.onPermissionPrimaryAction(initialNotice)
            XCTAssertTrue(card.isOpen)
            let cardTexts = try await texts(in: card.panelForTesting)
            XCTAssertTrue(cardTexts.contains(item.cardHint), "\(item.language) standalone card missing neutral copy: \(cardTexts)")
            XCTAssertTrue(cardTexts.contains(item.cardButton), "\(item.language) standalone card missing reopen button: \(cardTexts)")
            XCTAssertFalse(cardTexts.contains { $0.contains("tego kroku") || $0.contains("this step") },
                           "Standalone card must never promise returning to a wizard step")

            // 2. Close standalone card without grant -> bar names what's missing AND offers both Turn on + Reopen + Not now!
            card.close()
            let afterClose = try XCTUnwrap(panel.model.permissionNotice)
            XCTAssertEqual(afterClose.message, item.barMessage)
            XCTAssertTrue(afterClose.showsActions)
            XCTAssertEqual(afterClose.primaryAction, .relaunch)
            XCTAssertEqual(afterClose.secondaryAction, .turnOnWithCard)
            XCTAssertEqual(L10n.tr(afterClose.primaryButtonTitleKey, language: item.language.resolved()), item.barReopen)
            XCTAssertEqual(L10n.tr(try XCTUnwrap(afterClose.secondaryButtonTitleKey), language: item.language.resolved()), item.barTurnOn)
            XCTAssertEqual(L10n.tr("permission.missing.action.not_now", language: item.language.resolved()), item.barNotNow)

            // Secondary button ("Turn on" / "Włącz zgodę") re-opens System Settings + Permission Card!
            let openedBefore = permissions.openedSettings.count
            panel.model.onPermissionSecondaryAction(afterClose)
            XCTAssertEqual(permissions.openedSettings.count, openedBefore + 1)
            XCTAssertEqual(permissions.openedSettings.last, .screenRecording)
            XCTAssertTrue(card.isOpen)
            card.close()

            // 3. Another blocked screen command in same launch still gives both paths and names what's missing.
            coordinator.handle(.screenRecording, instruction: "Test 2")
            XCTAssertEqual(panel.model.permissionNotice?.message, item.barMessage)
            XCTAssertEqual(panel.model.permissionNotice?.primaryAction, .relaunch)
            XCTAssertEqual(panel.model.permissionNotice?.secondaryAction, .turnOnWithCard)

            // 4. After "Not now" (snoozed), quiet message STILL states what's missing and hides action buttons.
            panel.model.onPermissionNotNow(.screenRecording)
            XCTAssertNil(panel.model.permissionNotice)
            coordinator.handle(.screenRecording, instruction: "Test 3")
            let snoozedNotice = try XCTUnwrap(panel.model.permissionNotice)
            XCTAssertFalse(snoozedNotice.showsActions)
            XCTAssertEqual(snoozedNotice.message, item.barQuiet)

            // 5. Settings > Uprawnienia also shows neutral copy + Reopen button and invokes relaunch.
            var settingsRelaunched = 0
            let settingsWin = SettingsWindowController(
                settings: settings,
                permissions: permissions,
                screenRelaunchState: relaunchState,
                onOpenPermissionCard: { coordinator.openSettingsWithCard($0) },
                onRelaunchForScreenPermission: {
                    settingsRelaunched += 1
                    return nil
                },
                autosavesFrame: false
            )
            settingsWin.windowForTesting.alphaValue = 0
            settingsWin.windowForTesting.ignoresMouseEvents = true
            defer { settingsWin.forceCloseForTesting() }
            settingsWin.selectSection(.permissions)
            let settingsTexts = try await texts(in: settingsWin.windowForTesting)
            XCTAssertTrue(settingsTexts.contains(item.cardHint), "\(item.language) Settings missing neutral hint: \(settingsTexts)")
            XCTAssertTrue(settingsTexts.contains(item.cardButton), "\(item.language) Settings missing reopen button: \(settingsTexts)")
            try await press(item.cardButton, in: settingsWin.windowForTesting)
            XCTAssertEqual(settingsRelaunched, 1)
        }
    }

    func testW4SingleSharedPermissionCardAcrossWizardSettingsAndBar() {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        let sharedCard = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let coordinator = MissingPermissionCoordinator(
            permissions: permissions,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: sharedCard
        )
        let wizard = makeController(settings, permissions: permissions, initialPage: .screen, permissionCard: sharedCard)
        defer {
            sharedCard.close()
            wizard.windowForTesting.close()
        }

        // Wizard and coordinator reference the EXACT same PermissionCardController instance.
        XCTAssertTrue(wizard.permissionCardForTesting === sharedCard)

        // Open card from wizard (Screen), then open card from Settings/bar (Clicking):
        // reuses the single card, closes wizard's screenCardOpen cleanly, never opens two cards.
        wizard.openPermissionSettings(.screenRecording)
        XCTAssertTrue(sharedCard.isOpen)
        XCTAssertEqual(sharedCard.model.kind, .screenRecording)
        XCTAssertTrue(wizard.permissionStepsForTesting.screenCardOpen)

        coordinator.openSettingsWithCard(.accessibility)
        XCTAssertTrue(sharedCard.isOpen)
        XCTAssertEqual(sharedCard.model.kind, .accessibility)
        XCTAssertEqual(sharedCard.model.context, .standalone)
        XCTAssertFalse(wizard.permissionStepsForTesting.screenCardOpen,
                       "Switching shared card to standalone must end wizard's screenCardOpen state")
    }

    func testW5StoppedTaskPreservesOriginalInstructionAndAllSteersInOrderWithoutOverwritingUserDraft() async throws {
        let settings = makeSettings(language: .polish)
        let obs = ScreenObservation(
            appName: "Notes",
            pid: 100,
            canvas: .unknown,
            elements: [UIElementInfo(id: 1, role: "AXButton", label: "OK", frame: CGRect(x: 10, y: 10, width: 40, height: 20))],
            accessibilityAvailable: true,
            screenRecordingAvailable: false
        )
        let session = FakeSession()
        let ui = RecordingAgentUI()
        let agent = AgentController(
            session: session,
            perception: FakePerception(observation: obs),
            executor: ActionExecutor(resolver: StaticResolver(), overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false),
            ui: ui,
            settings: { AgentSettings(model: "sonnet", screenshotPolicy: .auto, aiActivated: true) }
        )

        agent.submit("Opisz wykres i porównaj z tabelą", source: .typed)
        try await Task.sleep(for: .milliseconds(60))
        // First turn is sent; user steers twice while busy.
        agent.submit("krócej", source: .typed)
        agent.submit("po polsku", source: .typed)
        // Interrupted turn finishes so the steer turn sends, then model asks for a screenshot -> stops!
        session.reply("")
        try await Task.sleep(for: .milliseconds(80))
        session.reply("look screenshot\n")
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(ui.missingPermissions.count, 1)
        XCTAssertEqual(
            ui.missingPermissions[0].1,
            "Opisz wykres i porównaj z tabelą\nkrócej\npo polsku",
            "Must preserve original instruction followed by all steers, each on a new line in order"
        )

        // Bar puts combined text into an empty field, and NEVER overwrites an existing user draft!
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let card = PermissionCardController(permissions: MockTicket08Permissions(), offscreen: true, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: MockTicket08Permissions(),
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card
        )
        coordinator.handle(.screenRecording, instruction: ui.missingPermissions[0].1)
        XCTAssertEqual(panel.model.input, "Opisz wykres i porównaj z tabelą\nkrócej\npo polsku")

        panel.model.input = "Mój własny szkic"
        coordinator.handle(.screenRecording, instruction: "Inne zatrzymane polecenie")
        XCTAssertEqual(panel.model.input, "Mój własny szkic", "Existing user draft must never be overwritten")
    }

    func testW6RelaunchUsesAppRelauncherChecksFailureAndPersistsOneShot0600BarDraft() throws {
        let dir = try makeTempDir()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let store = PendingBarDraftStore(folder: dir, now: { currentTime })

        // 1. Saves with POSIX mode 0600, reads once and deletes (one-shot), never returns twice.
        XCTAssertTrue(store.save("Opisz ten wykres\nkrócej"))
        let attrs = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600, "One-shot bar draft file must have 0600 permissions")

        let restored = store.consume()
        XCTAssertEqual(restored, "Opisz ten wykres\nkrócej")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "Draft file must be deleted on consume")
        XCTAssertNil(store.consume(), "Second consume must return nil")

        // 2. Expires after 10 minutes (600 s) and deletes the stale file.
        XCTAssertTrue(store.save("Stare polecenie"))
        currentTime = currentTime.addingTimeInterval(601)
        XCTAssertNil(store.consume(), "Draft older than 10 minutes must expire")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))

        // 3. Refuses API keys and passwords (never written to disk!).
        XCTAssertFalse(store.save("sk-ant-api03-1234567890abcdef1234567890abcdef"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertFalse(store.save("password: supersecret123"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))

        // 4. PermissionsManager fails cleanly without terminating if AppRelauncher.start throws, and coordinator deletes saved draft + reports error.
        let settings = makeSettings(language: .polish)
        let validBundle = try makeTempAppBundle(bundleID: "app.hyperglide.mac")
        var terminateCalled = false
        let failingManager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { .macOS27_2 },
            screenRecordingGranted: { false },
            accessibilityGranted: { false },
            openURL: { _ in true },
            settingsWindowFrame: { nil },
            isSystemSettingsRunning: { true },
            appBundleURL: { validBundle },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            hasOpenModalOrSheet: { false },
            startRelaunch: { _ in throw PermissionRelaunchError.launchFailed },
            terminateApp: { terminateCalled = true }
        ))
        let panel = CommandPanelController(settings: settings, offscreen: true)
        panel.model.input = "Zapisz ekran"
        let card = PermissionCardController(permissions: failingManager, offscreen: true, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: failingManager,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card,
            draftStore: store
        )

        let errorMessage = coordinator.relaunchAppPreservingBarDraft(reportInBar: true)
        XCTAssertFalse(terminateCalled, "App must NOT terminate when AppRelauncher.start fails")
        XCTAssertNotNil(errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "Draft file must be cleaned up when relaunch fails")

        // 5. On successful relaunch, draft is saved and AppDelegate.restorePendingBarDraft restores ONLY into panel.model.input (zero submissions).
        var launchedURL: URL?
        let okManager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { .macOS27_2 },
            screenRecordingGranted: { false },
            accessibilityGranted: { false },
            openURL: { _ in true },
            settingsWindowFrame: { nil },
            isSystemSettingsRunning: { true },
            appBundleURL: { validBundle },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            hasOpenModalOrSheet: { false },
            startRelaunch: { launchedURL = $0 },
            terminateApp: { terminateCalled = true }
        ))
        let okCoordinator = MissingPermissionCoordinator(
            permissions: okManager,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card,
            draftStore: store
        )
        XCTAssertNil(okCoordinator.relaunchAppPreservingBarDraft())
        XCTAssertEqual(launchedURL?.path, validBundle.path)
        XCTAssertTrue(terminateCalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))

        final class Spy: PanelDelegate {
            var submitted = 0
            func panelSubmitted(_ text: String) { submitted += 1 }
            func panelRequestedStop() {}
            func panelToggledVoice() {}
            func panelCancelledVoice() {}
            func panelRequestedSettings() {}
            func panelRequestedAISetup() {}
            func panelRequestedAISetup(target: SettingsAITarget) {}
            func panelSelectedModel(_ modelID: String) {}
            func panelRequestedNewConversation() {}
        }
        let nextLaunchPanel = CommandPanelController(settings: settings, offscreen: true)
        let spy = Spy()
        nextLaunchPanel.delegate = spy
        let restoredFromAppDelegate = AppDelegate.restorePendingBarDraft(from: store, into: nextLaunchPanel)
        XCTAssertEqual(restoredFromAppDelegate, "Zapisz ekran")
        XCTAssertEqual(nextLaunchPanel.model.input, "Zapisz ekran")
        XCTAssertEqual(spy.submitted, 0, "Restored draft must NEVER be submitted automatically")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testMinor1AppControlDeniedProbeRunsAsyncWithoutBlockingMainActorAndZeroIPCOn27_2() async {
        // On macOS 27.0.1 and 27.2, appControlDeniedAsync returns false immediately without touching AX.
        let denied27_0_1 = await ActuationAX.appControlDeniedAsync(pid: ProcessInfo.processInfo.processIdentifier, osVersion: .macOS27_0_1)
        let denied27_2 = await ActuationAX.appControlDeniedAsync(pid: ProcessInfo.processInfo.processIdentifier, osVersion: .macOS27_2)
        XCTAssertFalse(denied27_0_1)
        XCTAssertFalse(denied27_2)

        // On macOS 27.3, while an async AX probe is suspended (simulating a hung app), the main actor stays free.
        let settings = makeSettings(language: .polish)
        let resolver = StaticResolver()
        let executor = ActionExecutor(resolver: resolver, overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false)
        var mainActorRanDuringProbe = false
        var env = ActuationConsentEnvironment.live
        env.osVersion = { .macOS27_3 }
        env.isAccessibilityTrusted = { true }
        env.frontmostApp = { (pid: 999, name: "HungApp", bundleID: "com.example.hung") }
        env.windowOwners = { _ in [999] }
        env.hitElement = { _ in nil }
        env.isAppControlDenied = { _ in
            try? await Task.sleep(for: .milliseconds(40))
            return false
        }
        executor.consentEnvironmentForTesting = env
        executor.inputHooksForTesting = ActuationInputHooks(
            moveMouse: { _, _ in },
            click: { _, _, _, _ in }
        )
        executor.enqueue(.click(.point(CGPoint(x: 100, y: 100)), button: .left, count: 1, modifiers: []))
        let mainCheck = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(10))
            mainActorRanDuringProbe = true
        }
        await mainCheck.value
        await executor.drain()
        XCTAssertTrue(mainActorRanDuringProbe, "Main actor must remain responsive while AX denial probe runs")
    }

    func testMinor2ExecutorChecksTargetAppNotFrontmostAndScrollUnderCursorOn27_3() async throws {
        let settings = makeSettings(language: .polish)
        let mailPID: pid_t = 701
        let safariPID: pid_t = 702
        let resolver = StaticResolver()
        let executor = ActionExecutor(resolver: resolver, overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false)

        var clicked = 0
        var scrolled = 0
        var cursorPoint = CGPoint(x: 400, y: 400)
        var env = ActuationConsentEnvironment.live
        env.osVersion = { .macOS27_3 }
        env.isAccessibilityTrusted = { true }
        env.isAppControlDenied = { $0 == mailPID }
        // Frontmost is denied Mail, but target point belongs to allowed Safari!
        env.frontmostApp = { (pid: mailPID, name: "Mail", bundleID: "com.apple.mail") }
        env.windowOwners = { pt in pt.x < 300 ? [safariPID] : [mailPID] }
        env.hitElement = { _ in nil }
        executor.consentEnvironmentForTesting = env
        executor.inputHooksForTesting = ActuationInputHooks(
            mouseLocation: { cursorPoint },
            moveMouse: { _, _ in },
            click: { _, _, _, _ in clicked += 1 },
            scroll: { _, _, _ in scrolled += 1 }
        )

        let del = RecordingExecutorDelegate()
        executor.delegate = del

        // Click in allowed Safari window succeeds even though Mail is frontmost.
        executor.enqueue(.click(.point(CGPoint(x: 100, y: 100)), button: .left, count: 1, modifiers: []))
        await executor.drain()
        XCTAssertTrue(del.missingPermissions.isEmpty)
        XCTAssertEqual(clicked, 1)

        // Scroll without target when frontmost is allowed Safari, but cursor is over denied Mail -> stops!
        env.frontmostApp = { (pid: safariPID, name: "Safari", bundleID: "com.apple.Safari") }
        executor.consentEnvironmentForTesting = env
        cursorPoint = CGPoint(x: 400, y: 400) // over mailPID
        executor.enqueue(.scroll(nil, dx: 0, dy: -3))
        await executor.drain()
        XCTAssertEqual(del.missingPermissions.count, 1)
        XCTAssertEqual(scrolled, 0)
    }

    func testMinor3PermissionCardWarnsOnDMGAndTranslocatedApp() async throws {
        // Path detection for App Translocation.
        let translocatedURL = URL(fileURLWithPath: "/private/var/folders/xx/yy/T/AppTranslocation/ABC/d/Hyperglide.app")
        XCTAssertEqual(PermissionAppBundle.installState(for: translocatedURL), .translocated)

        for (language, state, expectedTitle, expectedDetailSnippet) in [
            (InterfaceLanguage.polish, PermissionBundleInstallState.readOnlyVolume, "Najpierw przenieś Hyperglide do Aplikacji", "obrazu dysku"),
            (InterfaceLanguage.polish, PermissionBundleInstallState.translocated, "Najpierw przenieś Hyperglide do Aplikacji", "tymczasowego folderu macOS"),
            (InterfaceLanguage.english, PermissionBundleInstallState.readOnlyVolume, "Move Hyperglide to Applications first", "disk image"),
            (InterfaceLanguage.english, PermissionBundleInstallState.translocated, "Move Hyperglide to Applications first", "temporary macOS folder"),
        ] {
            _ = makeSettings(language: language)
            let permissions = MockTicket08Permissions()
            permissions.osVersion = .macOS27_2
            permissions.mockInstallState = state
            let card = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 1.0)
            defer { card.close() }

            card.show(kind: .screenRecording, context: .onboarding)
            XCTAssertFalse(card.hasActiveTimersForTesting, "DMG/translocated card must not poll permissions")
            let shown = try await texts(in: card.panelForTesting)
            XCTAssertTrue(shown.contains(expectedTitle), "\(language) \(state) missing title: \(shown)")
            XCTAssertTrue(shown.contains { $0.contains(expectedDetailSnippet) }, "\(language) \(state) missing detail: \(shown)")
            XCTAssertFalse(shown.contains("Przeciągnij ikonę na listę.") || shown.contains("Drag this icon onto it."),
                           "DMG/translocated card must not tell user to drag the temporary bundle")
            XCTAssertFalse(shown.contains("Czekam na zgodę z macOS") || shown.contains("Waiting for macOS"),
                           "DMG/translocated card must not show waiting-for-macOS status: \(shown)")

            // Even if macOS permission flips while DMG card is shown, refreshNow must NOT confirm it.
            permissions.states[.screenRecording] = .granted
            card.refreshNow()
            XCTAssertFalse(card.model.isConfirmed)
            XCTAssertFalse(card.hasActiveTimersForTesting)
        }
    }

    func testMinor4ReminderSnoozeRespectsTimezoneChange() {
        let settings = makeSettings(language: .polish)
        var tz = TimeZone(identifier: "Europe/Warsaw")!
        // 2026-12-24 23:00 CET (UTC+1) = 2026-12-24 22:00 UTC = 2026-12-25 07:00 JST (Asia/Tokyo, UTC+9)!
        var warsawCal = Calendar(identifier: .gregorian)
        warsawCal.timeZone = tz
        let moment = warsawCal.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 23, minute: 0))!

        let policy = PermissionReminderPolicy(
            settings: settings,
            now: { moment },
            calendar: {
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = tz
                return cal
            }
        )

        policy.snoozeUntilEndOfDay(PermissionKind.screenRecording)
        XCTAssertTrue(policy.isSnoozed(PermissionKind.screenRecording))

        // Fly Warsaw -> Tokyo: same instant is now 2026-12-25 locally -> snooze must end!
        tz = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertFalse(policy.isSnoozed(PermissionKind.screenRecording))
    }

    func testMinor5LocalFeedbackAndPermissionGrantClearBarNotice() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let card = PermissionCardController(permissions: permissions, offscreen: true, confirmDismissDelay: 0.05, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: permissions,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card
        )
        defer { card.close() }

        // 1. Successful local feedback clears stale permission notice.
        coordinator.handle(.screenRecording, instruction: "Test")
        XCTAssertNotNil(panel.model.permissionNotice)
        panel.showLocalFeedback("Gotowe", error: false)
        XCTAssertNil(panel.model.permissionNotice, "Successful local command must clear permission notice")

        // 2. Granting permission clears matching bar notice when card closes.
        coordinator.handle(.accessibility(appName: nil), instruction: "Kliknij")
        XCTAssertNotNil(panel.model.permissionNotice)
        card.show(kind: .accessibility, context: .standalone)
        permissions.states[.accessibility] = .granted
        card.refreshNow()
        for _ in 0..<25 where card.isOpen {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(panel.model.permissionNotice, "Granting permission must clear matching bar notice")
    }

    func testMinor6PermissionStatusChangeUpdatesOnboardingImmediately() {
        let settings = makeSettings(language: .polish)
        settings.setOnboardingScreenRelaunchAttempted(true)
        let permissions = MockTicket08Permissions()
        let controller = makeController(settings, permissions: permissions, initialPage: .screen)
        defer { controller.windowForTesting.close() }

        permissions.states[.screenRecording] = .granted
        // Single refresh must immediately update onboardingScreenRelaunchAttempted (no 1-poll willSet lag!).
        controller.refreshPermissionsForTesting()
        XCTAssertFalse(settings.onboardingScreenRelaunchAttempted,
                       "First status change must clear relaunch marker immediately without willSet lag")
        XCTAssertTrue(controller.permissionStepsForTesting.screenReturnedAfterRelaunch)
    }

    func testMinor8ScreenObservationFormatsPerAppDenialForModel() {
        let obs = ScreenObservation(
            appName: "Mail",
            bundleID: "com.apple.mail",
            pid: 777,
            canvas: .unknown,
            elements: [],
            accessibilityAvailable: true,
            screenRecordingAvailable: true,
            accessibilityDeniedForApp: "Mail"
        )
        let formatted = ObservationFormatter.format(obs)
        XCTAssertTrue(formatted.contains("macOS denied Accessibility control for \"Mail\""), formatted)
        XCTAssertFalse(formatted.contains("click by coordinates"), formatted)
    }

    func testMinor9PerAppSnoozeDoesNotSilenceOverallClickingReminder() {
        let settings = makeSettings(language: .polish)
        let policy = PermissionReminderPolicy(settings: settings)

        policy.snoozeUntilEndOfDay(.accessibility(appName: "Mail"))
        XCTAssertTrue(policy.isSnoozed(.accessibility(appName: "Mail")))
        XCTAssertFalse(policy.isSnoozed(.accessibility(appName: nil)),
                       "Snoozing one app must NOT silence overall clicking reminders")
        XCTAssertFalse(policy.isSnoozed(.accessibility(appName: "Safari")),
                       "Snoozing Mail must NOT silence Safari")
    }

    func testSteps4And5HonorPostStepChangeGuardAndRejectKeyRepeats() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        let controller = makeController(settings, permissions: permissions, initialPage: .ai)
        let window = controller.windowForTesting
        let pager = controller.pagerForTesting
        var clock: TimeInterval = 50
        pager.now = { clock }
        defer { window.close() }

        // Navigate to Step 4 (.screen) -> immediately within 0.4 s, primary action is blocked!
        pager.go(to: .screen)
        try await settle(window)
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertTrue(permissions.openedSettings.isEmpty, "Primary action must be blocked within 0.4 s of step change")

        // After >= 0.4 s, primary action succeeds!
        clock += 0.45
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertEqual(permissions.openedSettings, [.screenRecording])
        controller.permissionCardForTesting.close()

        // Navigate to Step 5 (.clicking) -> blocked within 0.4 s, allowed after 0.4 s!
        pager.go(to: .clicking)
        try await settle(window)
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertEqual(permissions.openedSettings, [.screenRecording])

        clock += 0.45
        try await press("Otwórz Ustawienia", in: window)
        XCTAssertEqual(permissions.openedSettings, [.screenRecording, .accessibility])
    }

    // MARK: - Post-merge (08 + 09) Collision & Astra Visual Polish Tests

    func testMergeCollision1Step6OpensMicrophoneAndSpeechSettingsWithoutCard() async throws {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        permissions.states[.microphone] = .denied
        permissions.states[.speechRecognition] = .denied
        let controller = makeController(settings, permissions: permissions, initialPage: .microphone)
        defer { controller.windowForTesting.close() }

        // Direct openPermissionSettings for microphone & speechRecognition opens System Settings without the floating card.
        controller.openPermissionSettings(.microphone)
        controller.openPermissionSettings(.speechRecognition)
        XCTAssertEqual(permissions.openedSettings, [.microphone, .speechRecognition])
        XCTAssertFalse(controller.permissionCardForTesting.isOpen)

        // Step 6 voiceState denied-permission action also opens Microphone / Speech System Settings cleanly.
        permissions.openedSettings.removeAll()
        controller.voiceStateForTesting.openSystemSettingsForDeniedPermission()
        XCTAssertEqual(permissions.openedSettings, [.microphone])
        XCTAssertFalse(controller.permissionCardForTesting.isOpen)
    }

    func testMergeCollision2OpeningScreenOrClickingSettingsClosesTrialGateAndMicrophone() async throws {
        let settings = makeSettings(language: .polish)
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let permissions = MockTicket08Permissions()
        permissions.states[.microphone] = .granted
        var openMics = 0
        var closedMics = 0
        let (store, session) = try makeReadyLocalTrialSession(
            settings: settings,
            onOpenMic: { openMics += 1 },
            onCloseMic: { closedMics += 1 }
        )
        for _ in 0..<40 where !store.isReady {
            try await Task.sleep(for: .milliseconds(15))
        }
        let gate = TrialShortcutGate(onBarPress: {}, onBarRelease: {}, onCancelBarCaptureAndResetPTT: {})
        let controller = makeController(
            settings,
            permissions: permissions,
            initialPage: .trial,
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate
        )
        defer { controller.windowForTesting.close() }

        controller.syncTrialGateForTesting()
        XCTAssertTrue(gate.isTrialOpen)
        controller.trialStateForTesting.pressVoice()
        XCTAssertTrue(controller.isTrialVoiceActive)
        XCTAssertEqual(openMics, 1)

        // Opening System Settings from Step 4 or 5 must close the trial gate and stop the trial microphone.
        controller.openPermissionSettings(.screenRecording)
        XCTAssertFalse(gate.isTrialOpen, "Opening Screen settings must close Step 7 shortcut gate")
        XCTAssertFalse(controller.isTrialVoiceActive, "Opening Screen settings must stop active trial microphone")
        XCTAssertEqual(closedMics, 1)
    }

    func testMergeCollision3RelaunchClosesActiveTrialAndBarMicrophoneBeforeExit() async throws {
        let settings = makeSettings(language: .polish)
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let permissions = MockTicket08Permissions()
        permissions.states[.microphone] = .granted
        var events: [String] = []
        let (store, session) = try makeReadyLocalTrialSession(
            settings: settings,
            onOpenMic: { events.append("mic_open") },
            onCloseMic: { events.append("mic_close") }
        )
        for _ in 0..<40 where !store.isReady {
            try await Task.sleep(for: .milliseconds(15))
        }
        let gate = TrialShortcutGate(onBarPress: {}, onBarRelease: {}, onCancelBarCaptureAndResetPTT: {})
        let controller = makeController(
            settings,
            permissions: permissions,
            initialPage: .trial,
            onRelaunchApp: {
                events.append("relaunch")
            },
            voiceModel: store,
            trialVoiceSession: session,
            trialGate: gate
        )
        defer { controller.windowForTesting.close() }

        controller.syncTrialGateForTesting()
        controller.trialStateForTesting.pressVoice()
        XCTAssertTrue(controller.isTrialVoiceActive)

        controller.relaunchForScreenPermission()
        XCTAssertFalse(controller.isTrialVoiceActive)
        XCTAssertFalse(gate.isTrialOpen)
        XCTAssertEqual(events, ["mic_open", "mic_close", "relaunch"],
                       "Microphone MUST close before relaunch runs")

        // Standalone MissingPermissionCoordinator also closes bar microphone before relaunch.
        var barEvents: [String] = []
        let validBundle = try makeTempAppBundle(bundleID: "app.hyperglide.mac")
        let okManager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { .macOS27_2 },
            screenRecordingGranted: { false },
            accessibilityGranted: { false },
            openURL: { _ in true },
            settingsWindowFrame: { nil },
            isSystemSettingsRunning: { true },
            appBundleURL: { validBundle },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            hasOpenModalOrSheet: { false },
            startRelaunch: { _ in barEvents.append("start_relaunch") },
            terminateApp: { barEvents.append("terminate") }
        ))
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let card = PermissionCardController(permissions: okManager, offscreen: true, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: okManager,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card,
            onBeforeRelaunch: { barEvents.append("close_mic") }
        )
        XCTAssertNil(coordinator.relaunchAppPreservingBarDraft())
        XCTAssertEqual(barEvents, ["close_mic", "start_relaunch", "terminate"])
    }

    func testMergeCollision4EscapeClosesTrialMicThenPermissionCardThenWindowOneStepAtATime() async throws {
        let settings = makeSettings(language: .polish)
        settings.voiceAccuracy = .parakeetV3
        settings.localPushToTalk = true
        let permissions = MockTicket08Permissions()
        permissions.states[.microphone] = .granted
        let (store, session) = try makeReadyLocalTrialSession(settings: settings)
        for _ in 0..<40 where !store.isReady {
            try await Task.sleep(for: .milliseconds(15))
        }
        let controller = makeController(
            settings,
            permissions: permissions,
            initialPage: .screen,
            voiceModel: store,
            trialVoiceSession: session
        )
        let window = controller.windowForTesting
        window.orderFront(nil)
        defer { window.close() }

        // Case A: Permission Card open on Step 4 -> 1st Esc closes ONLY the card (window stays open); 2nd Esc closes window.
        controller.openPermissionSettings(.screenRecording)
        XCTAssertTrue(controller.permissionCardForTesting.isOpen)
        XCTAssertTrue(window.isVisible)

        controller.handleWindowEscape()
        XCTAssertFalse(controller.permissionCardForTesting.isOpen, "1st Esc closes Permission Card only")
        XCTAssertTrue(window.isVisible, "1st Esc must NOT close the wizard window when the card was open")
        XCTAssertTrue(controller.permissionStepsForTesting.screenReturnedWithoutPermission)

        controller.handleWindowEscape()
        XCTAssertFalse(window.isVisible, "2nd Esc closes the wizard window")

        // Case B: Trial microphone active -> 1st Esc stops ONLY the microphone (window stays open); 2nd Esc closes window.
        window.orderFront(nil)
        controller.pagerForTesting.go(to: .trial)
        controller.trialStateForTesting.pressVoice()
        XCTAssertTrue(controller.isTrialVoiceActive)

        controller.handleWindowEscape()
        XCTAssertFalse(controller.isTrialVoiceActive, "1st Esc stops trial microphone only")
        XCTAssertTrue(window.isVisible, "1st Esc must NOT close the wizard window while stopping trial mic")

        controller.handleWindowEscape()
        XCTAssertFalse(window.isVisible, "2nd Esc closes the wizard window")
    }

    func testAstraPolishCopyAndBehaviorAcrossSteps2_6_7AndDMGCard() async throws {
        for (language, orbDetail, voiceDetail, voiceFootnote, typingSub, finishLabel, sampleCmd, trialDetail) in [
            (
                InterfaceLanguage.polish,
                "Kliknij kulkę, żeby otworzyć pasek.",
                "Wybierz sposób rozpoznawania mowy. Możesz też pisać.",
                "Rozmowa i mikrofon w pasku wymagają osobnej zgody na Apple Speech.",
                "Bez uprawnień",
                "Zaczynamy",
                "Pokaż komendy",
                "To pierwsza próba. Działa bez AI i bez zgód."
            ),
            (
                InterfaceLanguage.english,
                "Click the orb to open the bar.",
                "Choose how to recognize speech. You can also type.",
                "Talk and the bar microphone require separate permission for Apple Speech.",
                "No permissions",
                "Get started",
                "Show commands",
                "Your first try. It works without AI or permissions."
            ),
        ] {
            let settings = makeSettings(language: language)
            let permissions = MockTicket08Permissions()
            let controller = makeController(settings, permissions: permissions, initialPage: .presence)
            let window = controller.windowForTesting
            let pager = controller.pagerForTesting
            defer { window.close() }

            // Astra #6: Step 2 orb description.
            var shown = try await texts(in: window)
            XCTAssertTrue(shown.contains(orbDetail), "\(language) Step 2 missing orb detail: \(shown)")

            // Astra #1, #2, #7: Step 6 subtitle, footnote, and typing subtitle.
            pager.go(to: .microphone)
            try await settle(window)
            shown = try await texts(in: window)
            XCTAssertTrue(shown.contains(voiceDetail), "\(language) Step 6 missing subtitle: \(shown)")
            XCTAssertTrue(shown.contains(voiceFootnote), "\(language) Step 6 missing footnote: \(shown)")
            XCTAssertTrue(shown.contains { $0.contains(typingSub) }, "\(language) Step 6 missing typing subtitle: \(shown)")

            // Astra #3, #4, #8: Step 7 before & after success + wizard-only catalog order (Shelf first, then models).
            pager.go(to: .trial)
            try await settle(window)
            shown = try await texts(in: window)
            XCTAssertTrue(shown.contains(trialDetail), "\(language) Step 7 should show trial detail before success")

            let wizardGroups = OnboardingTrialEvaluator.activeCatalogGroups(for: settings)
            XCTAssertEqual(wizardGroups.prefix(2).map(\.id), ["notes", "model"],
                           "Wizard Step 7 list must start with Shelf (notes), then Models & reasoning (model)")
            XCTAssertEqual(SettingsCommandCatalog.groups.prefix(2).map(\.id), ["model", "notes"],
                           "Settings > Commands order must remain untouched")

            controller.trialStateForTesting.submit(sampleCmd)
            try await settle(window)
            shown = try await texts(in: window)
            XCTAssertFalse(shown.contains(trialDetail),
                           "\(language) Step 7 after success must hide first-trial instruction: \(shown)")
            XCTAssertFalse(shown.contains { $0.contains("Esc zatrzymuje mikrofon") || $0.contains("Esc stops the mic") },
                           "\(language) Step 7 after success must hide mic usage hint: \(shown)")
            XCTAssertTrue(shown.contains(finishLabel), "\(language) Step 7 after success missing \(finishLabel): \(shown)")
        }
    }

    // MARK: - App startup never opens wizard/card on missing permissions; Orb works without permissions

    func testK5StartupNeverOpensWizardOrCardWithMissingPermissionsAndOrbWorks() {
        let settings = makeSettings(language: .polish)
        settings.markOnboardingCompleted()
        let permissions = MockTicket08Permissions()
        XCTAssertEqual(permissions.accessStatus(.screenRecording), .denied)
        XCTAssertEqual(permissions.accessStatus(.accessibility), .denied)

        let manual = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: settings.isOnboardingFinished,
            savedStep: settings.onboardingStep,
            isLegacyIncomplete: false,
            lastLaunchedVersion: "0.7.0",
            currentVersion: "0.7.0",
            hasExistingProfile: true,
            launchedAsLoginItem: false
        )
        XCTAssertEqual(manual.action, .showBarWithoutFocus)

        let login = OnboardingLaunchPolicy.resolve(
            isOnboardingFinished: settings.isOnboardingFinished,
            savedStep: settings.onboardingStep,
            isLegacyIncomplete: false,
            lastLaunchedVersion: "0.7.0",
            currentVersion: "0.7.0",
            hasExistingProfile: true,
            launchedAsLoginItem: true
        )
        XCTAssertEqual(login.action, .openNothing)

        let card = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
        XCTAssertFalse(card.isOpen)

        let panel = CommandPanelController(settings: settings, offscreen: true)
        let orb = OrbController(bar: panel, settings: settings, offscreen: true, toggleBar: {}, openAppearance: {})
        orb.start()
        XCTAssertTrue(orb.isOrbOnScreen)
        orb.stop()
    }

    // MARK: - More regressions

    func testN2RelaunchValidatesExistingBundleAndMatchingIdentifierBeforeTerminating() throws {
        let dir = try makeTempDir()
        let missingURL = dir.appendingPathComponent("MovedHyperglide.app", isDirectory: true)
        var startCalls = 0
        var terminateCalls = 0

        // 1. Missing bundle (moved out of Downloads/temp folder while running): throws missingBundle, never launches or quits!
        let missingManager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { .macOS27_2 },
            screenRecordingGranted: { false },
            accessibilityGranted: { false },
            openURL: { _ in true },
            settingsWindowFrame: { nil },
            isSystemSettingsRunning: { true },
            appBundleURL: { missingURL },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            hasOpenModalOrSheet: { false },
            startRelaunch: { _ in startCalls += 1 },
            terminateApp: { terminateCalls += 1 }
        ))
        XCTAssertThrowsError(try missingManager.relaunchApp()) { error in
            XCTAssertEqual(error as? PermissionRelaunchError, .missingBundle)
            let desc = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertTrue(desc.contains("Aplikacji") || desc.contains("Applications"), "Error must advise opening from Applications: \(desc)")
        }
        XCTAssertEqual(startCalls, 0)
        XCTAssertEqual(terminateCalls, 0)

        // 2. Existing bundle with wrong CFBundleIdentifier: throws missingBundle, never launches or quits!
        let wrongIDBundle = try makeTempAppBundle(bundleID: "com.example.otherapp")
        let wrongIDManager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { .macOS27_2 },
            screenRecordingGranted: { false },
            accessibilityGranted: { false },
            openURL: { _ in true },
            settingsWindowFrame: { nil },
            isSystemSettingsRunning: { true },
            appBundleURL: { wrongIDBundle },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            hasOpenModalOrSheet: { false },
            startRelaunch: { _ in startCalls += 1 },
            terminateApp: { terminateCalls += 1 }
        ))
        XCTAssertThrowsError(try wrongIDManager.relaunchApp()) { error in
            XCTAssertEqual(error as? PermissionRelaunchError, .missingBundle)
        }
        XCTAssertEqual(startCalls, 0)
        XCTAssertEqual(terminateCalls, 0)

        // 3. Shared check surfaces error in bar coordinator AND wizard without terminating or leaving a stale draft.
        let settings = makeSettings(language: .polish)
        let draftStore = PendingBarDraftStore(folder: try makeTempDir())
        let panel = CommandPanelController(settings: settings, offscreen: true)
        panel.model.input = "Zapisz ekran"
        let card = PermissionCardController(permissions: missingManager, offscreen: true, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: missingManager,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card,
            draftStore: draftStore
        )
        let barError = coordinator.relaunchAppPreservingBarDraft(reportInCard: true, reportInBar: true)
        XCTAssertNotNil(barError)
        XCTAssertEqual(card.model.relaunchError, barError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draftStore.fileURL.path))

        let wizard = OnboardingWindowController(
            settings: settings,
            initialPage: .screen,
            claudeStatus: { ClaudeStatus() },
            permissions: missingManager,
            hotKeyName: "⌃⌥Space",
            permissionCardOffscreen: true,
            yieldToPreviousApp: {}
        )
        defer { wizard.windowForTesting.close() }
        wizard.relaunchForScreenPermission()
        XCTAssertNotNil(wizard.permissionStepsForTesting.screenRelaunchError)
        XCTAssertFalse(settings.onboardingScreenRelaunchAttempted)
        XCTAssertEqual(terminateCalls, 0)

        // 4. Valid existing bundle with matching CFBundleIdentifier succeeds!
        let validBundle = try makeTempAppBundle(bundleID: "app.hyperglide.mac")
        let validManager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { .macOS27_2 },
            screenRecordingGranted: { false },
            accessibilityGranted: { false },
            openURL: { _ in true },
            settingsWindowFrame: { nil },
            isSystemSettingsRunning: { true },
            appBundleURL: { validBundle },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            hasOpenModalOrSheet: { false },
            startRelaunch: { _ in startCalls += 1 },
            terminateApp: { terminateCalls += 1 }
        ))
        XCTAssertNoThrow(try validManager.relaunchApp())
        XCTAssertEqual(startCalls, 1)
        XCTAssertEqual(terminateCalls, 1)
    }

    func testN3_1PerceptionEngineResolvePerAppDenialGuardsVersionAndBundleLazily() {
        // Place 1: PerceptionEngine OS version + bundle guard (and Minor #7 lazy bundle check + Minor #8 window apiDisabled).
        var bundleChecked = false
        let denied27_0_1 = PerceptionEngine.resolvePerAppAccessibilityDenial(
            accessibilityAvailable: true,
            apiDisabled: true,
            osVersion: .macOS27_0_1,
            appName: "Safari",
            appBundleExists: { bundleChecked = true; return true }
        )
        XCTAssertNil(denied27_0_1, "27.0.1 must NEVER report per-app denial")
        XCTAssertFalse(bundleChecked, "27.0.1 must NEVER check bundle existence on disk")

        let denied27_2 = PerceptionEngine.resolvePerAppAccessibilityDenial(
            accessibilityAvailable: true,
            apiDisabled: true,
            osVersion: .macOS27_2,
            appName: "Safari",
            appBundleExists: { bundleChecked = true; return true }
        )
        XCTAssertNil(denied27_2, "27.2 must NEVER report per-app denial")
        XCTAssertFalse(bundleChecked, "27.2 must NEVER check bundle existence on disk")

        let denied27_3Deleted = PerceptionEngine.resolvePerAppAccessibilityDenial(
            accessibilityAvailable: true,
            apiDisabled: true,
            osVersion: .macOS27_3,
            appName: "HelperApp",
            appBundleExists: { bundleChecked = true; return false }
        )
        XCTAssertNil(denied27_3Deleted, "Deleted bundle must NEVER report per-app denial on 27.3")
        XCTAssertTrue(bundleChecked)

        let denied27_3Valid = PerceptionEngine.resolvePerAppAccessibilityDenial(
            accessibilityAvailable: true,
            apiDisabled: true,
            osVersion: .macOS27_3,
            appName: "Safari",
            appBundleExists: { true }
        )
        XCTAssertEqual(denied27_3Valid, "Safari")

        let deniedNoGeneralAccess = PerceptionEngine.resolvePerAppAccessibilityDenial(
            accessibilityAvailable: false,
            apiDisabled: true,
            osVersion: .macOS27_3,
            appName: "Safari",
            appBundleExists: { true }
        )
        XCTAssertNil(deniedNoGeneralAccess)

        // Minor #8: focused-window .apiDisabled aborts ONLY when detectWindowAPIDisabled is true (27.3+).
        XCTAssertFalse(PerceptionAXWorker.shouldAbortWindowReadOnAPIDisabled(.apiDisabled, detectWindowAPIDisabled: false))
        XCTAssertTrue(PerceptionAXWorker.shouldAbortWindowReadOnAPIDisabled(.apiDisabled, detectWindowAPIDisabled: true))
        XCTAssertFalse(PerceptionAXWorker.shouldAbortWindowReadOnAPIDisabled(.cannotComplete, detectWindowAPIDisabled: true))
    }

    func testN3_2NoteCaptureSelectionIgnoresAPIDisabledOn27_0_1AndDeniesOn27_3() async {
        // Place 2: NoteCapture.read(.selection) on 27.0.1 vs 27.3 (plus Minor #7 zero bundle check on 27.0.1).
        let settings = makeSettings(language: .polish)
        var deniedProbeCalled = false
        var bundleChecked = false

        do {
            _ = try await NoteCapture.read(
                .selection,
                settings: settings,
                osVersion: { .macOS27_0_1 },
                hasAccessibilityPermission: { true },
                isAppControlDenied: { _ in deniedProbeCalled = true; return true },
                frontApp: { (pid: 777, name: "Safari") },
                appBundleExists: { _ in bundleChecked = true; return true },
                readSelectedText: { _ in .apiDisabled }
            )
            XCTFail("Expected NoteError.noSelection on 27.0.1")
        } catch {
            XCTAssertEqual(error as? NoteError, .noSelection, "27.0.1 apiDisabled must stay NoteError.noSelection, not PermissionMissingError")
            XCTAssertNil(error as? PermissionMissingError)
        }
        XCTAssertFalse(deniedProbeCalled, "27.0.1 must not invoke per-app denial probe")
        XCTAssertFalse(bundleChecked, "27.0.1 must not check app bundle on disk")

        // On 27.3 with existing bundle, .apiDisabled from selection read throws PermissionMissingError naming the app.
        do {
            _ = try await NoteCapture.read(
                .selection,
                settings: settings,
                osVersion: { .macOS27_3 },
                hasAccessibilityPermission: { true },
                isAppControlDenied: { _ in false },
                frontApp: { (pid: 777, name: "Safari") },
                appBundleExists: { _ in bundleChecked = true; return true },
                readSelectedText: { _ in .apiDisabled }
            )
            XCTFail("Expected PermissionMissingError on 27.3")
        } catch {
            XCTAssertEqual(error as? PermissionMissingError, PermissionMissingError(.accessibility(appName: "Safari")))
        }
        XCTAssertTrue(bundleChecked)
    }

    func testN3_3FieldPasteSettleAndPasteIgnoreAPIDisabledOn27_0_1AndDenyOn27_3() async {
        // Place 3: FieldPaste.settle AND FieldPaste.paste on 27.0.1 vs 27.3.
        let place = CommandTarget(pid: 888, bundleID: "com.example.editor", windowNumber: 1, element: nil, selection: nil, t3: nil)
        var deniedCalled = false
        var env27_0_1 = FieldPasteEnvironment()
        env27_0_1.osVersion = { .macOS27_0_1 }
        env27_0_1.hasAccessibilityPermission = { true }
        env27_0_1.isAppControlDenied = { _ in deniedCalled = true; return true }
        env27_0_1.look = {
            FieldLook(
                frontPID: 888,
                windowNumber: 1,
                field: ActuationAX.FocusedField(element: nil, role: nil, security: .unknown),
                isEditable: nil,
                state: nil,
                isTerminalField: nil
            )
        }

        // settle on 27.0.1 must NOT throw PermissionMissingError (falls through to legacy FieldPasteError).
        do {
            try await FieldPaste.settle(place, for: .text("Hello"), environment: env27_0_1)
            XCTFail("Expected FieldPasteError, not success with nil element")
        } catch {
            XCTAssertNil(error as? PermissionMissingError, "27.0.1 settle must never throw PermissionMissingError: \(error)")
            XCTAssertNotNil(error as? FieldPasteError)
        }
        XCTAssertFalse(deniedCalled)

        // paste on 27.0.1 must NOT throw PermissionMissingError (falls through to FieldPasteError.unknownPlace).
        do {
            _ = try await FieldPaste.paste(.text("Hello"), into: place, environment: env27_0_1) {
                XCTFail("Should fail on nil element before insertion")
                throw FieldPasteError.unknownPlace
            }
            XCTFail("Expected FieldPasteError.unknownPlace")
        } catch {
            XCTAssertEqual(error as? FieldPasteError, .unknownPlace, "27.0.1 paste must never throw PermissionMissingError: \(error)")
            XCTAssertNil(error as? PermissionMissingError)
        }
        XCTAssertFalse(deniedCalled)

        // On 27.3, BOTH settle and paste MUST throw PermissionMissingError when app control is denied.
        var env27_3 = env27_0_1
        env27_3.osVersion = { .macOS27_3 }
        env27_3.isAppControlDenied = { _ in true }

        do {
            try await FieldPaste.settle(place, for: .text("Hello"), environment: env27_3)
            XCTFail("Expected PermissionMissingError on 27.3 settle")
        } catch {
            XCTAssertNotNil(error as? PermissionMissingError)
        }

        do {
            _ = try await FieldPaste.paste(.text("Hello"), into: place, environment: env27_3) {
                throw FieldPasteError.unknownPlace
            }
            XCTFail("Expected PermissionMissingError on 27.3 paste")
        } catch {
            XCTAssertNotNil(error as? PermissionMissingError)
        }
    }

    func testN3_4ActuationAXAppControlDeniedSkipsDeletedBundleOn27_3() async {
        // Place 4: ActuationAX.appControlDeniedAsync checks bundle existence before probing AX.
        final class Flag: @unchecked Sendable { var called = false }
        let probeFlag = Flag()
        let denied = await ActuationAX.appControlDeniedAsync(
            pid: 4242,
            osVersion: .macOS27_3,
            bundleExists: { _ in false },
            probe: { _ in
                probeFlag.called = true
                return true
            }
        )
        XCTAssertFalse(denied, "Deleted bundle must never be reported as per-app denial")
        XCTAssertFalse(probeFlag.called, "Deleted bundle must skip AX probe")
    }

    func testN3_5ActuationAXAppControlDeniedRunsProbeOffMainThreadOn27_3() async {
        // Place 5: ActuationAX.appControlDeniedAsync MUST execute the blocking probe off the main thread.
        final class Box: @unchecked Sendable { var wasOnMainThread: Bool? }
        let box = Box()
        let denied = await ActuationAX.appControlDeniedAsync(
            pid: 4242,
            osVersion: .macOS27_3,
            bundleExists: { _ in true },
            probe: { _ in
                box.wasOnMainThread = Thread.isMainThread
                return true
            }
        )
        XCTAssertTrue(denied)
        XCTAssertEqual(box.wasOnMainThread, false, "AX probe MUST run off the main thread so a hung app cannot freeze the UI")
    }

    func testN3_6AppDelegateAwayObserverClosesPermissionCardOnAwayEvent() {
        // Place 6: AppDelegate.makeAwayObserver closes permissionCard on screen lock / display sleep.
        let permissions = MockTicket08Permissions()
        let card = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
        card.show(kind: .screenRecording, context: .standalone)
        XCTAssertTrue(card.isOpen)

        let fakeWorkspace = NotificationCenter()
        let uniqueLock = Notification.Name("app.hyperglide.test.away.\(UUID().uuidString)")
        var voiceResets = 0
        let observer = AppDelegate.makeAwayObserver(
            workspaceCenter: fakeWorkspace,
            lockCenter: .default(),
            lockEvent: uniqueLock,
            onResetVoice: { voiceResets += 1 },
            permissionCard: card
        )
        defer {
            observer.stop()
            card.close()
        }

        fakeWorkspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(voiceResets, 1)
        XCTAssertFalse(card.isOpen, "Away event must close Permission Card immediately")
        XCTAssertFalse(card.hasActiveTimersForTesting)
    }

    func testN3_7AppDelegateRestorePendingBarDraftPopulatesFieldWithoutSubmitting() throws {
        // Place 7: AppDelegate.restorePendingBarDraft puts saved draft into input field and NEVER submits.
        final class SubmitSpy: PanelDelegate {
            var submitted: [String] = []
            func panelSubmitted(_ text: String) { submitted.append(text) }
            func panelRequestedStop() {}
            func panelToggledVoice() {}
            func panelCancelledVoice() {}
            func panelRequestedSettings() {}
            func panelRequestedAISetup() {}
            func panelRequestedAISetup(target: SettingsAITarget) {}
            func panelSelectedModel(_ modelID: String) {}
            func panelRequestedNewConversation() {}
        }

        let dir = try makeTempDir()
        let store = PendingBarDraftStore(folder: dir)
        XCTAssertTrue(store.save("Otwórz raport w Safari"))

        let settings = makeSettings(language: .polish)
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let spy = SubmitSpy()
        panel.delegate = spy

        let restored = AppDelegate.restorePendingBarDraft(from: store, into: panel)
        XCTAssertEqual(restored, "Otwórz raport w Safari")
        XCTAssertEqual(panel.model.input, "Otwórz raport w Safari")
        XCTAssertTrue(spy.submitted.isEmpty, "Restored bar draft must NEVER be submitted automatically")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "One-shot file must be deleted on restore")
    }

    func testPart5Minor1PendingBarDraftRejectsPasswordPinAndCodeWithDigitsButKeepsSourceCode() throws {
        let dir = try makeTempDir()
        let store = PendingBarDraftStore(folder: dir)

        let rejected = [
            "moje hasło to Kot12345!",
            "zmień hasła w panelu",
            "zaloguj się hasłem tajnym",
            "podaj haslo do bazy",
            "PIN 4821",
            "wpisz pin do karty",
            "my password is secret",
            "enter passcode 9988",
            "wpisz kod 123456",
            "verification code 8842",
        ]
        for secret in rejected {
            XCTAssertFalse(store.save(secret), "Must reject secret-like draft: \(secret)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        }

        let allowed = [
            "popraw kod źródłowy w tym pliku",
            "refactor source code cleanly",
            "spin the wheel and pick a color",
        ]
        for safe in allowed {
            XCTAssertTrue(store.save(safe), "Must allow safe draft: \(safe)")
            XCTAssertEqual(store.consume(), safe)
        }
    }

    func testPart5Minor2TerminateSavesBarDraftWhenScreenSettingsOpenedWithoutGrant() throws {
        let dir = try makeTempDir()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let store = PendingBarDraftStore(folder: dir, now: { currentTime })
        let permissions = MockTicket08Permissions()
        permissions.states[.screenRecording] = .denied
        let relaunchState = ScreenPermissionRelaunchState()

        // Without opening Settings first: does NOT save on terminate.
        XCTAssertFalse(AppDelegate.savePendingBarDraftOnTerminateIfNeeded(
            screenRelaunchState: relaunchState,
            permissions: permissions,
            draftText: "Opisz wykres",
            store: store
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))

        // After opening Screen Recording settings while still ungranted (e.g. macOS "Quit & Reopen"): saves!
        relaunchState.markSettingsOpened(currentlyGranted: false)
        XCTAssertTrue(AppDelegate.savePendingBarDraftOnTerminateIfNeeded(
            screenRelaunchState: relaunchState,
            permissions: permissions,
            draftText: "Opisz wykres",
            store: store
        ))
        XCTAssertEqual(store.consume(), "Opisz wykres")

        // Still rejects secrets on terminate.
        XCTAssertFalse(AppDelegate.savePendingBarDraftOnTerminateIfNeeded(
            screenRelaunchState: relaunchState,
            permissions: permissions,
            draftText: "moje hasło to 1234",
            store: store
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))

        // Same 10-minute TTL applies.
        XCTAssertTrue(AppDelegate.savePendingBarDraftOnTerminateIfNeeded(
            screenRelaunchState: relaunchState,
            permissions: permissions,
            draftText: "Pokaż slajd",
            store: store
        ))
        currentTime = currentTime.addingTimeInterval(601)
        XCTAssertNil(store.consume())

        // If Screen Recording is already granted, does NOT save on terminate.
        permissions.states[.screenRecording] = .granted
        XCTAssertFalse(AppDelegate.savePendingBarDraftOnTerminateIfNeeded(
            screenRelaunchState: relaunchState,
            permissions: permissions,
            draftText: "Opisz wykres",
            store: store
        ))
    }

    func testPart5Minor3StopDuring27_3ProbeEmitsZeroScrollMoveOrDrag() async {
        let settings = makeSettings(language: .polish)
        settings.confirmEveryChange = false

        // Test scroll, move, and drag separately: Stop fires while 27.3 AX probe is awaiting -> ZERO input events!
        for actionKind in ["scroll", "move", "drag"] {
            let resolver = StaticResolver()
            let executor = ActionExecutor(resolver: resolver, overlay: NoOpOverlay(), settings: settings, prewarmLauncher: false)
            var moveCount = 0
            var scrollCount = 0
            var dragCount = 0

            var env = ActuationConsentEnvironment.live
            env.osVersion = { .macOS27_3 }
            env.isAccessibilityTrusted = { true }
            env.frontmostApp = { (pid: 702, name: "Safari", bundleID: "com.apple.Safari") }
            env.windowOwners = { _ in [702] }
            env.hitElement = { _ in nil }
            env.isAppControlDenied = { [weak executor] _ in
                try? await Task.sleep(for: .milliseconds(25))
                executor?.cancelAll()
                return false
            }
            executor.consentEnvironmentForTesting = env
            executor.inputHooksForTesting = ActuationInputHooks(
                moveMouse: { _, _ in moveCount += 1 },
                drag: { _, _, _, _ in dragCount += 1 },
                scroll: { _, _, _ in scrollCount += 1 }
            )

            switch actionKind {
            case "scroll":
                executor.enqueue(.scroll(.point(CGPoint(x: 200, y: 200)), dx: 0, dy: -3))
            case "move":
                executor.enqueue(.move(.point(CGPoint(x: 200, y: 200))))
            case "drag":
                executor.enqueue(.drag(from: .point(CGPoint(x: 150, y: 150)), to: .point(CGPoint(x: 260, y: 260))))
            default:
                break
            }
            await executor.drain()

            XCTAssertEqual(scrollCount, 0, "Stop during 27.3 probe must emit zero scrolls (\(actionKind))")
            XCTAssertEqual(moveCount, 0, "Stop during 27.3 probe must emit zero moves (\(actionKind))")
            XCTAssertEqual(dragCount, 0, "Stop during 27.3 probe must emit zero drags (\(actionKind))")
        }
    }

    func testPart5Minor4WizardOpeningScreenSettingsSetsSharedScreenRelaunchState() {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        let relaunchState = ScreenPermissionRelaunchState()
        let sharedCard = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
        let wizard = OnboardingWindowController(
            settings: settings,
            initialPage: .screen,
            claudeStatus: { ClaudeStatus() },
            permissions: permissions,
            hotKeyName: "⌃⌥Space",
            permissionCard: sharedCard,
            screenRelaunchState: relaunchState,
            permissionCardOffscreen: true,
            yieldToPreviousApp: {}
        )
        defer {
            sharedCard.close()
            wizard.windowForTesting.close()
        }

        XCTAssertFalse(relaunchState.openedSettingsWithoutGrant)
        wizard.openPermissionSettings(.screenRecording)
        XCTAssertTrue(relaunchState.openedSettingsWithoutGrant, "Opening Screen Recording settings from wizard must set screenRelaunchState")
        sharedCard.close()

        let panel = CommandPanelController(settings: settings, offscreen: true)
        let coordinator = MissingPermissionCoordinator(
            permissions: permissions,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: sharedCard,
            screenRelaunchState: relaunchState
        )
        coordinator.handle(.screenRecording, instruction: "Co jest na ekranie?")
        XCTAssertEqual(panel.model.permissionNotice?.message,
                       "Nie widzę ekranu. Jeśli zgoda jest już włączona, otwórz Hyperglide ponownie.")
        XCTAssertEqual(panel.model.permissionNotice?.primaryAction, .relaunch)
        XCTAssertEqual(panel.model.permissionNotice?.secondaryAction, .turnOnWithCard)
    }

    func testPart5Minor5BarPermissionNoticeClearsOnShowAndFocusWhenGrantedWithZeroTimers() {
        let settings = makeSettings(language: .polish)
        let permissions = MockTicket08Permissions()
        permissions.osVersion = .macOS27_3
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let card = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: permissions,
            reminders: PermissionReminderPolicy(settings: settings),
            panel: panel,
            card: card
        )

        // 1. General clicking notice clears on show() once clicking permission is granted outside the card.
        coordinator.handle(.accessibility(appName: nil), instruction: "Kliknij Zapisz")
        XCTAssertNotNil(panel.model.permissionNotice)
        permissions.states[.accessibility] = .granted
        panel.show()
        XCTAssertNil(panel.model.permissionNotice, "Stale clicking notice must clear on bar show() once granted")

        // 2. General clicking notice also clears on focusInput() (bar gets keyboard).
        permissions.states[.accessibility] = .denied
        coordinator.handle(.accessibility(appName: nil), instruction: "Kliknij Anuluj")
        XCTAssertNotNil(panel.model.permissionNotice)
        permissions.states[.accessibility] = .granted
        panel.focusInput()
        XCTAssertNil(panel.model.permissionNotice, "Stale clicking notice must clear when bar gets keyboard focus")

        // 3. Per-app denial notice on 27.3 must NOT clear just because overall AXIsProcessTrusted() is true.
        coordinator.handle(.accessibility(appName: "Safari"), instruction: "Kliknij w Safari")
        XCTAssertNotNil(panel.model.permissionNotice)
        panel.show()
        panel.focusInput()
        XCTAssertNotNil(panel.model.permissionNotice, "Per-app denial must not clear from overall Accessibility trust")
    }

    func testPart5Minor9PermissionMonitorRefreshQueriesMacOSOncePerPermission() {
        @MainActor
        final class CountingPermissions: PermissionsProviding {
            var osVersion: PermissionOSVersion = .macOS27_3
            var stateCalls: [PermissionKind: Int] = [:]
            var accessStatusCalls: [PermissionKind: Int] = [:]
            var states: [PermissionKind: PermissionState] = [
                .screenRecording: .denied,
                .accessibility: .granted,
                .microphone: .granted,
                .speechRecognition: .notDetermined,
            ]

            func state(_ kind: PermissionKind) -> PermissionState {
                stateCalls[kind, default: 0] += 1
                return states[kind] ?? .notDetermined
            }

            func accessStatus(_ kind: PermissionKind) -> PermissionAccessStatus {
                accessStatusCalls[kind, default: 0] += 1
                return PermissionAccessStatus.from(kind: kind, state: state(kind), osVersion: osVersion)
            }

            func request(_ kind: PermissionKind) async -> PermissionState { state(kind) }
            func openSystemSettings(_ kind: PermissionKind) {}
        }

        let spy = CountingPermissions()
        let monitor = UIPermissionMonitor(permissions: spy) // calls refresh() once on init
        for kind in PermissionKind.allCases {
            XCTAssertEqual(spy.stateCalls[kind], 1, "init refresh must query macOS once for \(kind)")
            XCTAssertEqual(spy.accessStatusCalls[kind, default: 0], 0, "refresh must not double-query via accessStatus for \(kind)")
        }
        XCTAssertEqual(monitor.accessStatus(.accessibility), .grantedUnknownScope)
        XCTAssertEqual(monitor.accessStatus(.screenRecording), .denied)

        monitor.refresh()
        for kind in PermissionKind.allCases {
            XCTAssertEqual(spy.stateCalls[kind], 2, "second refresh must add exactly one macOS query for \(kind)")
        }
    }

    func testAudit12aW1RelaunchBlockedByOpenSheetOrModalShowsErrorInAllFourSurfacesWithoutDraftOrShell() async throws {
        // Shared helper reports blocking modal window cleanly without spawning any UI.
        let dummyWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                                   styleMask: [.titled], backing: .buffered, defer: true)
        XCTAssertFalse(AppRelauncher.hasOpenModalOrSheet(modalWindow: nil, useLiveModalWindow: false, windows: [dummyWindow]))
        XCTAssertTrue(AppRelauncher.hasOpenModalOrSheet(modalWindow: dummyWindow, useLiveModalWindow: false, windows: []))

        let validBundle = try makeTempAppBundle(bundleID: "app.hyperglide.mac")
        for (language, expectedError, reopenButton) in [
            (InterfaceLanguage.polish, "Jest otwarte okno edycji. Najpierw je zapisz albo zamknij.", "Otwórz Hyperglide ponownie"),
            (InterfaceLanguage.english, "An editor is open. Save or close it first.", "Reopen Hyperglide"),
        ] {
            let settings = makeSettings(language: language)
            var shellStarts = 0
            var terminateCalls = 0
            let blockedManager = PermissionsManager(environment: PermissionsManager.Environment(
                osVersion: { .macOS27_2 },
                screenRecordingGranted: { false },
                accessibilityGranted: { false },
                openURL: { _ in true },
                settingsWindowFrame: { nil },
                isSystemSettingsRunning: { true },
                appBundleURL: { validBundle },
                expectedBundleIdentifier: { "app.hyperglide.mac" },
                hasOpenModalOrSheet: { true },
                startRelaunch: { _ in shellStarts += 1 },
                terminateApp: { terminateCalls += 1 }
            ))

            XCTAssertThrowsError(try blockedManager.relaunchApp()) { error in
                XCTAssertEqual(error as? PermissionRelaunchError, .openModalOrSheet)
                XCTAssertEqual((error as? LocalizedError)?.errorDescription, expectedError)
            }
            XCTAssertEqual(shellStarts, 0)
            XCTAssertEqual(terminateCalls, 0)

            // 1 & 2. Card + Bar: error visible in both, zero shells started, draft file NOT left on disk.
            let draftStore = PendingBarDraftStore(folder: try makeTempDir())
            let panel = CommandPanelController(settings: settings, offscreen: true)
            panel.model.input = "Zapisz ekran"
            let card = PermissionCardController(permissions: blockedManager, offscreen: true, pollInterval: 0)
            let relaunchState = ScreenPermissionRelaunchState()
            relaunchState.markSettingsOpened(currentlyGranted: false)
            let coordinator = MissingPermissionCoordinator(
                permissions: blockedManager,
                reminders: PermissionReminderPolicy(settings: settings),
                panel: panel,
                card: card,
                screenRelaunchState: relaunchState,
                draftStore: draftStore
            )
            let returnedError = coordinator.relaunchAppPreservingBarDraft(reportInCard: true, reportInBar: true)
            XCTAssertEqual(returnedError, expectedError)
            XCTAssertEqual(card.model.relaunchError, expectedError)
            XCTAssertEqual(panel.model.messages.last?.text, expectedError)
            XCTAssertFalse(FileManager.default.fileExists(atPath: draftStore.fileURL.path),
                           "Draft file must not remain on disk when relaunch is blocked by an open sheet")
            XCTAssertEqual(shellStarts, 0)
            XCTAssertEqual(terminateCalls, 0)

            // 3. Wizard: error visible on Step 4, onboardingScreenRelaunchAttempted stays false, zero shells started.
            let wizard = OnboardingWindowController(
                settings: settings,
                initialPage: .screen,
                claudeStatus: { ClaudeStatus() },
                permissions: blockedManager,
                hotKeyName: "⌃⌥Space",
                permissionCardOffscreen: true,
                yieldToPreviousApp: {}
            )
            defer { wizard.windowForTesting.close() }
            wizard.relaunchForScreenPermission()
            XCTAssertEqual(wizard.permissionStepsForTesting.screenRelaunchError, expectedError)
            XCTAssertFalse(settings.onboardingScreenRelaunchAttempted)
            XCTAssertEqual(shellStarts, 0)

            // 4. Settings > Permissions: pressing Reopen displays the same error, zero shells started.
            let settingsWin = SettingsWindowController(
                settings: settings,
                permissions: blockedManager,
                screenRelaunchState: relaunchState,
                onRelaunchForScreenPermission: { coordinator.relaunchAppPreservingBarDraft() },
                autosavesFrame: false
            )
            settingsWin.windowForTesting.alphaValue = 0
            settingsWin.windowForTesting.ignoresMouseEvents = true
            defer { settingsWin.forceCloseForTesting() }
            settingsWin.selectSection(.permissions)
            try await press(reopenButton, in: settingsWin.windowForTesting)
            let settingsTexts = try await texts(in: settingsWin.windowForTesting)
            XCTAssertTrue(settingsTexts.contains(expectedError), "\(language) Settings must show open-editor error: \(settingsTexts)")
            XCTAssertEqual(shellStarts, 0)
            XCTAssertEqual(terminateCalls, 0)
        }
    }

    func testAudit12aW1RepeatedRelaunchWithRefusedTerminationSpawnsOnlyOneShell() throws {
        let validBundle = try makeTempAppBundle(bundleID: "app.hyperglide.mac")
        var shellStarts = 0
        var shellWaits = false
        var terminateCalls = 0
        let manager = PermissionsManager(environment: PermissionsManager.Environment(
            osVersion: { .macOS27_2 },
            screenRecordingGranted: { false },
            accessibilityGranted: { false },
            openURL: { _ in true },
            settingsWindowFrame: { nil },
            isSystemSettingsRunning: { true },
            appBundleURL: { validBundle },
            expectedBundleIdentifier: { "app.hyperglide.mac" },
            hasOpenModalOrSheet: { false },
            startRelaunch: { _ in shellStarts += 1; shellWaits = true },
            isRelaunchWaiting: { shellWaits },
            terminateApp: { terminateCalls += 1 } // simulates macOS refusing terminate (process stays alive)
        ))

        try manager.relaunchApp()
        try manager.relaunchApp()

        XCTAssertEqual(shellStarts, 1, "Second relaunch attempt in the same process must NOT spawn a second shell")
        XCTAssertEqual(terminateCalls, 2, "Second relaunch attempt must still retry terminateApp()")

        // The shell gives up after a minute. Without a new one the app would quit and never come back.
        shellWaits = false
        try manager.relaunchApp()
        XCTAssertEqual(shellStarts, 2)
        XCTAssertEqual(terminateCalls, 3)
    }

    func testAudit12aD2CompletedOnboardingRelaunchFromStep4DoesNotMarkStillDeniedOnReopen() async throws {
        let settings = makeSettings(language: .polish)
        settings.markOnboardingCompleted()
        XCTAssertTrue(settings.isOnboardingFinished)

        let permissions = MockTicket08Permissions()
        permissions.states[.screenRecording] = .denied
        var relaunched = 0

        let firstWizard = OnboardingWindowController(
            settings: settings,
            initialPage: .screen,
            claudeStatus: { ClaudeStatus() },
            permissions: permissions,
            hotKeyName: "⌃⌥Space",
            onRelaunchApp: { relaunched += 1 },
            permissionCardOffscreen: true,
            yieldToPreviousApp: {}
        )
        firstWizard.relaunchForScreenPermission()
        firstWizard.windowForTesting.close()

        XCTAssertEqual(relaunched, 1)
        XCTAssertFalse(settings.onboardingScreenRelaunchAttempted,
                       "Completed onboarding must NOT persist onboardingScreenRelaunchAttempted")

        // Next time the wizard is opened manually from menu, Step 4 must NOT start in "Still can't see screen".
        let reopenedWizard = OnboardingWindowController(
            settings: settings,
            initialPage: .screen,
            claudeStatus: { ClaudeStatus() },
            permissions: permissions,
            hotKeyName: "⌃⌥Space",
            permissionCardOffscreen: true,
            yieldToPreviousApp: {}
        )
        defer { reopenedWizard.windowForTesting.close() }
        XCTAssertFalse(reopenedWizard.permissionStepsForTesting.screenStillDeniedAfterRelaunch)
        let reopenedTexts = try await texts(in: reopenedWizard.windowForTesting)
        XCTAssertFalse(reopenedTexts.contains { $0.contains("Nadal nie widzę ekranu") },
                       "Reopened completed wizard must not start at still-denied copy: \(reopenedTexts)")
    }

    // MARK: - Evidence screenshots (gated by HG_ONB_EVIDENCE_08)

    func testRenderEvidenceScreenshots08WhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["HG_ONB_EVIDENCE_08"], !path.isEmpty else {
            throw XCTSkip("manual evidence capture (set HG_ONB_EVIDENCE_08)")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func save(_ window: NSWindow, _ name: String) {
            let result = window.uiDebugSnapshot(to: folder.appendingPathComponent("\(name).png"))
            XCTAssertTrue(result.hasPrefix("window "), result)
        }

        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            let settings = makeSettings(language: language)
            let permissions = MockTicket08Permissions()
            let controller = makeController(settings, permissions: permissions, initialPage: .screen)
            let window = controller.windowForTesting
            let pager = controller.pagerForTesting
            defer { window.close() }

            // Step 2 (Presence): orb description (Astra #6)
            pager.go(to: .presence)
            try await settle(window, milliseconds: 350)
            save(window, "step2-presence-\(code)")

            // Step 4 (Screen): all states
            pager.go(to: .screen)
            try await settle(window, milliseconds: 350)
            save(window, "step4-screen-before-\(code)")

            controller.openPermissionSettings(.screenRecording)
            try await settle(window, milliseconds: 350)
            save(window, "step4-screen-card-open-\(code)")

            controller.permissionCardForTesting.close()
            try await settle(window, milliseconds: 350)
            save(window, "step4-screen-returned-\(code)")

            settings.setOnboardingScreenRelaunchAttempted(true)
            let stillDenied = makeController(settings, permissions: permissions, initialPage: .screen)
            try await settle(stillDenied.windowForTesting, milliseconds: 350)
            save(stillDenied.windowForTesting, "step4-screen-still-denied-\(code)")
            stillDenied.windowForTesting.close()

            permissions.states[.screenRecording] = .granted
            let grantedRelaunch = makeController(settings, permissions: permissions, initialPage: .screen)
            try await settle(grantedRelaunch.windowForTesting, milliseconds: 350)
            save(grantedRelaunch.windowForTesting, "step4-screen-granted-\(code)")
            grantedRelaunch.windowForTesting.close()

            // Step 5 (Clicking): all states (27.2 & 27.3)
            permissions.osVersion = .macOS27_3
            permissions.states[.accessibility] = .denied
            pager.go(to: .clicking)
            try await settle(window, milliseconds: 350)
            save(window, "step5-clicking-before-\(code)")

            controller.openPermissionSettings(.accessibility)
            try await settle(window, milliseconds: 350)
            save(window, "step5-clicking-card-open-\(code)")

            controller.permissionCardForTesting.close()
            try await settle(window, milliseconds: 350)
            save(window, "step5-clicking-returned-\(code)")

            permissions.osVersion = .macOS27_2
            permissions.states[.accessibility] = .granted
            controller.refreshPermissionsForTesting()
            try await settle(window, milliseconds: 350)
            save(window, "step5-clicking-granted-27-2-\(code)")

            permissions.osVersion = .macOS27_3
            controller.refreshPermissionsForTesting()
            try await settle(window, milliseconds: 350)
            save(window, "step5-clicking-granted-27-3-\(code)")

            // Step 6 (Microphone) and Step 7 (Trial before & after success) for post-merge Astra verification
            pager.go(to: .microphone)
            try await settle(window, milliseconds: 350)
            save(window, "step6-microphone-\(code)")

            pager.go(to: .trial)
            try await settle(window, milliseconds: 350)
            save(window, "step7-trial-before-\(code)")

            controller.trialStateForTesting.submit(language == .polish ? "Pokaż komendy" : "Show commands")
            try await settle(window, milliseconds: 350)
            save(window, "step7-trial-success-\(code)")

            // Permission Card variants (onboarding 27.2/27.3, standalone reopen, DMG move warning, confirmed)
            let cardPerms = MockTicket08Permissions()
            let card = PermissionCardController(permissions: cardPerms, offscreen: true, confirmDismissDelay: 60, pollInterval: 0)
            defer { card.close() }

            cardPerms.osVersion = .macOS27_2
            card.show(kind: .screenRecording, context: .onboarding)
            try await settle(card.panelForTesting, milliseconds: 250)
            _ = card.debugSnapshot(to: folder.appendingPathComponent("card-screen-27-2-\(code).png"))

            card.show(kind: .screenRecording, context: .standalone)
            try await settle(card.panelForTesting, milliseconds: 250)
            _ = card.debugSnapshot(to: folder.appendingPathComponent("card-screen-standalone-\(code).png"))

            cardPerms.mockInstallState = .readOnlyVolume
            card.show(kind: .screenRecording, context: .onboarding)
            try await settle(card.panelForTesting, milliseconds: 250)
            _ = card.debugSnapshot(to: folder.appendingPathComponent("card-dmg-warning-\(code).png"))
            cardPerms.mockInstallState = nil

            cardPerms.osVersion = .macOS27_2
            card.show(kind: .accessibility, context: .onboarding)
            try await settle(card.panelForTesting, milliseconds: 250)
            _ = card.debugSnapshot(to: folder.appendingPathComponent("card-clicking-27-2-\(code).png"))

            cardPerms.osVersion = .macOS27_3
            card.show(kind: .accessibility, context: .onboarding)
            try await settle(card.panelForTesting, milliseconds: 250)
            _ = card.debugSnapshot(to: folder.appendingPathComponent("card-clicking-27-3-\(code).png"))

            cardPerms.states[.accessibility] = .granted
            card.refreshNow()
            try await settle(card.panelForTesting, milliseconds: 250)
            _ = card.debugSnapshot(to: folder.appendingPathComponent("card-confirmed-\(code).png"))
            card.close()

            // Command Bar missing-permission notices (screen, screen reopen, snoozed, per-app denied)
            let barPanel = CommandPanelController(settings: settings, offscreen: true)
            let barCard = PermissionCardController(permissions: cardPerms, offscreen: true, pollInterval: 0)
            let barRelaunchState = ScreenPermissionRelaunchState()
            let barCoord = MissingPermissionCoordinator(
                permissions: cardPerms,
                reminders: PermissionReminderPolicy(settings: settings),
                panel: barPanel,
                card: barCard,
                screenRelaunchState: barRelaunchState
            )
            cardPerms.states[.screenRecording] = .denied
            barCoord.handle(.screenRecording, instruction: language == .polish ? "Co jest na ekranie?" : "What's on my screen?")
            try await Task.sleep(for: .milliseconds(250))
            _ = barPanel.debugSnapshot(to: folder.appendingPathComponent("bar-missing-screen-\(code).png"))

            barRelaunchState.markSettingsOpened(currentlyGranted: false)
            settings.hybridBar = false
            barPanel.model.hybridBar = false
            barPanel.model.input = ""
            barCoord.handle(.screenRecording, instruction: language == .polish ? "Co jest na ekranie?" : "What's on my screen?")
            try await Task.sleep(for: .milliseconds(250))
            _ = barPanel.debugSnapshot(to: folder.appendingPathComponent("bar-screen-reopen-\(code).png"))
            _ = barPanel.debugSnapshot(to: folder.appendingPathComponent("bar-screen-reopen-classic-\(code).png"))

            settings.hybridBar = true
            barPanel.model.hybridBar = true
            try await Task.sleep(for: .milliseconds(250))
            _ = barPanel.debugSnapshot(to: folder.appendingPathComponent("bar-screen-reopen-hybrid-\(code).png"))
            settings.hybridBar = false
            barPanel.model.hybridBar = false

            barRelaunchState.sync(granted: true)
            barCoord.notNow(for: .screenRecording)
            barPanel.model.input = ""
            barCoord.handle(.screenRecording, instruction: language == .polish ? "Zapisz ekran na półce" : "Save screenshot to shelf")
            try await Task.sleep(for: .milliseconds(250))
            _ = barPanel.debugSnapshot(to: folder.appendingPathComponent("bar-missing-screen-snoozed-\(code).png"))

            barPanel.model.input = ""
            barCoord.handle(.accessibility(appName: "Mail"), instruction: language == .polish ? "Wyślij wiadomość" : "Send the email")
            try await Task.sleep(for: .milliseconds(250))
            _ = barPanel.debugSnapshot(to: folder.appendingPathComponent("bar-app-denied-\(code).png"))
        }
    }
}
