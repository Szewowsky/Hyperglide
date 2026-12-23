import AppKit
import Carbon
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

@MainActor
private final class MockLoginItemService: LoginItemService {
    var status: LoginItemStatus
    var registerError: Error?
    var unregisterError: Error?
    var statusAfterRegister: LoginItemStatus?
    var statusAfterUnregister: LoginItemStatus?

    private(set) var registerCallCount = 0
    private(set) var unregisterCallCount = 0
    private(set) var openSettingsCallCount = 0

    init(initialStatus: LoginItemStatus = .notRegistered) {
        self.status = initialStatus
    }

    func register() throws {
        registerCallCount += 1
        if let registerError {
            if let statusAfterRegister { status = statusAfterRegister }
            throw registerError
        }
        status = statusAfterRegister ?? .enabled
    }

    func unregister() throws {
        unregisterCallCount += 1
        if let unregisterError {
            if let statusAfterUnregister { status = statusAfterUnregister }
            throw unregisterError
        }
        status = statusAfterUnregister ?? .notRegistered
    }

    func openSystemSettingsLoginItems() {
        openSettingsCallCount += 1
    }
}

@MainActor
private final class LoginTestPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .granted }
    func request(_ kind: PermissionKind) async -> PermissionState { .granted }
    func openSystemSettings(_ kind: PermissionKind) {}
}

@MainActor
private final class LoginTestRegistrar: HotKeyRegistrar {
    final class Registration: HotKeyRegistration { func unregister() {} }
    func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                  onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? { Registration() }
}

@MainActor
final class LoginItemTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"),
            with: NSNumber(value: true),
            with: "AXEnhancedUserInterface"
        )
    }

    override func tearDown() {
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"),
            with: NSNumber(value: false),
            with: "AXEnhancedUserInterface"
        )
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        super.tearDown()
    }

    private func makeDefaults() -> (suite: String, defaults: UserDefaults) {
        let suite = "app.glide.tests.login-item-\(UUID().uuidString)"
        suites.append(suite)
        return (suite, InMemoryDefaults(suiteName: suite)!)
    }

    private func makeSettingsWindow(
        settings: AppSettings,
        loginItem: LoginItemController
    ) -> (controller: SettingsWindowController, window: NSWindow) {
        let controller = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: LoginTestPermissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: LoginTestRegistrar()),
            loginItem: loginItem,
            autosavesFrame: false
        )
        let window = Mirror(reflecting: controller).children.first { $0.label == "window" }?.value as! NSWindow
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setContentSize(NSSize(width: 960, height: 1200))
        return (controller, window)
    }

    private func accessibleTexts(in window: NSWindow) async throws -> [String] {
        window.contentView?.layoutSubtreeIfNeeded()
        _ = readAccessibleTexts(in: window)
        try await Task.sleep(for: .milliseconds(80))
        return readAccessibleTexts(in: window)
    }

    private func readAccessibleTexts(in window: NSWindow) -> [String] {
        guard let content = window.contentView else { return [] }
        var texts: [String] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? {
                object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
            }
            for name in ["accessibilityLabel", "accessibilityTitle", "accessibilityHelp", "accessibilityValue"] {
                let value = read(name)
                if let text = value as? String ?? (value as? NSAttributedString)?.string, !text.isEmpty {
                    texts.append(text)
                }
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            if let view = object as? NSView {
                view.subviews.forEach(visit)
            }
        }
        visit(content)
        return texts
    }

    // MARK: - Acceptance tests (K10)

    func testEnableCallsRegisterOnceAndDisableCallsUnregisterWithoutAddingUserDefaultsKey() {
        let (suite, defaults) = makeDefaults()
        let beforeKeys = Set(defaults.persistentDomain(forName: suite)?.keys ?? Dictionary<String, Any>().keys)

        let service = MockLoginItemService(initialStatus: .notRegistered)
        let controller = LoginItemController(service: service)

        XCTAssertFalse(controller.isEnabled, "Must default to disabled when not registered")
        XCTAssertEqual(controller.status, .notRegistered)

        controller.setEnabled(true)
        XCTAssertEqual(service.registerCallCount, 1)
        XCTAssertEqual(service.unregisterCallCount, 0)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertNil(controller.errorMessage)

        controller.setEnabled(false)
        XCTAssertEqual(service.registerCallCount, 1)
        XCTAssertEqual(service.unregisterCallCount, 1)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.status, .notRegistered)
        XCTAssertNil(controller.errorMessage)

        let afterKeys = Set(defaults.persistentDomain(forName: suite)?.keys ?? Dictionary<String, Any>().keys)
        XCTAssertEqual(afterKeys, beforeKeys, "Login item state must not add keys to UserDefaults")
    }

    func testRegistrationErrorShowsMessageAndRevertsToSystemStatus() async throws {
        usePolishInterface()
        let (_, defaults) = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let service = MockLoginItemService(initialStatus: .notRegistered)
        service.registerError = NSError(domain: "TestError", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Brak uprawnień testowych",
        ])
        let loginItem = LoginItemController(service: service)
        let (windowController, window) = makeSettingsWindow(settings: settings, loginItem: loginItem)
        windowController.selectSection(.behavior)

        loginItem.setEnabled(true)

        XCTAssertEqual(service.registerCallCount, 1)
        XCTAssertFalse(loginItem.isEnabled)
        XCTAssertEqual(loginItem.status, .notRegistered)
        let errorMessage = try XCTUnwrap(loginItem.errorMessage)
        XCTAssertTrue(errorMessage.contains("Brak uprawnień testowych"), errorMessage)

        let texts = try await accessibleTexts(in: window)
        XCTAssertTrue(texts.contains { $0.contains("Uruchamiaj przy starcie systemu") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.contains(errorMessage) }, "\(texts)")
    }

    func testRequiresApprovalShowsPolishExplanationAndSystemSettingsButton() async throws {
        usePolishInterface()
        let (_, defaults) = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let service = MockLoginItemService(initialStatus: .notRegistered)
        service.statusAfterRegister = .requiresApproval
        let loginItem = LoginItemController(service: service)
        let (windowController, window) = makeSettingsWindow(settings: settings, loginItem: loginItem)
        windowController.selectSection(.behavior)

        loginItem.setEnabled(true)

        XCTAssertEqual(loginItem.status, .requiresApproval)
        XCTAssertFalse(loginItem.isEnabled)
        XCTAssertTrue(loginItem.needsApproval)

        let texts = try await accessibleTexts(in: window)
        XCTAssertTrue(texts.contains { $0.contains("Otwórz Ustawienia systemowe") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.contains("Hyperglide") && $0.contains("zatwierdzenia") }, "\(texts)")

        loginItem.openSystemSettings()
        XCTAssertEqual(service.openSettingsCallCount, 1)
    }

    func testExternalStatusChangeIsVisibleAfterRefreshAndForegroundNotification() {
        let (_, defaults) = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        let service = MockLoginItemService(initialStatus: .notRegistered)
        let loginItem = LoginItemController(service: service)
        let (windowController, _) = makeSettingsWindow(settings: settings, loginItem: loginItem)
        windowController.selectSection(.behavior)

        XCTAssertFalse(loginItem.isEnabled)

        // User enables Hyperglide in System Settings outside the app.
        service.status = .enabled
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertTrue(loginItem.isEnabled)
        XCTAssertEqual(loginItem.status, .enabled)

        // User disables it again outside the app, then reopens Settings.
        service.status = .notRegistered
        windowController.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertFalse(loginItem.isEnabled)
        XCTAssertEqual(loginItem.status, .notRegistered)
    }

    func testStatusMenuItemReflectsStateTogglesAndRefreshesOnMenuOpen() throws {
        usePolishInterface()
        let (suite, defaults) = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let studio = GlideStudioMode(defaults: defaults)
        let service = MockLoginItemService(initialStatus: .notRegistered)
        let loginItem = LoginItemController(service: service)
        var attentionCalls = 0

        let controller = StatusItemController(
            settings: settings,
            hotKeyName: "⌥Space",
            onShowPanel: {},
            onStopTask: {},
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onQuit: {},
            studioMode: studio,
            loginItem: loginItem,
            onLoginItemNeedsAttention: { attentionCalls += 1 }
        )
        addTeardownBlock {
            MainActor.assumeIsolated { controller.removeStatusItemForTesting() }
        }

        let beforeKeys = Set(defaults.persistentDomain(forName: suite)?.keys ?? Dictionary<String, Any>().keys)
        let menu = try XCTUnwrap(controller.menuForTesting)
        let item = try XCTUnwrap(menu.items.first { $0.title == "Uruchamiaj przy starcie systemu" })
        XCTAssertEqual(item.state, .off)

        guard let action = item.action, let target = item.target else {
            XCTFail("Menu item missing target/action")
            return
        }
        _ = (target as AnyObject).perform(action, with: item)
        XCTAssertEqual(service.registerCallCount, 1)
        XCTAssertEqual(item.state, .on)
        XCTAssertEqual(attentionCalls, 0)

        // External change in System Settings -> opening the menu refreshes the checkmark.
        service.status = .notRegistered
        controller.menuWillOpen(menu)
        XCTAssertEqual(item.state, .off)

        // Triggering when macOS requires approval notifies the attention handler and keeps checkmark off.
        service.statusAfterRegister = .requiresApproval
        _ = (target as AnyObject).perform(action, with: item)
        XCTAssertEqual(item.state, .off)
        XCTAssertEqual(attentionCalls, 1)

        let afterKeys = Set(defaults.persistentDomain(forName: suite)?.keys ?? Dictionary<String, Any>().keys)
        XCTAssertEqual(afterKeys, beforeKeys, "Menu toggle must not write login item state to UserDefaults")
    }

    func testSMAppServiceAppearsOnlyInSingleAdapterFileInSources() throws {
        let sources = Self.root.appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }

        var smAppServiceFiles: [String] = []
        var serviceManagementImportFiles: [String] = []
        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            let relative = file.path.components(separatedBy: "/Sources/").last ?? file.path
            if content.contains("SMAppService") {
                smAppServiceFiles.append(relative)
            }
            if content.contains("import ServiceManagement") {
                serviceManagementImportFiles.append(relative)
            }
        }

        XCTAssertEqual(smAppServiceFiles, ["Glide/System/LoginItemService.swift"])
        XCTAssertEqual(serviceManagementImportFiles, ["Glide/System/LoginItemService.swift"])
    }

    func testLaunchedAsLoginItemDetectionAndSilentStartupPolicy() {
        XCTAssertFalse(AppLaunchContext.isLaunchedAsLoginItem(event: nil))

        let normalOpen = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        XCTAssertFalse(AppLaunchContext.isLaunchedAsLoginItem(event: normalOpen))

        let loginOpen = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        loginOpen.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        XCTAssertTrue(AppLaunchContext.isLaunchedAsLoginItem(event: loginOpen))

        XCTAssertEqual(AppLaunchContext.initialPresentation(needsSetup: false, launchedAsLoginItem: true), .none)
        XCTAssertEqual(AppLaunchContext.initialPresentation(needsSetup: true, launchedAsLoginItem: true), .none)
        XCTAssertEqual(AppLaunchContext.initialPresentation(needsSetup: false, launchedAsLoginItem: false), .panel)
        XCTAssertEqual(AppLaunchContext.initialPresentation(needsSetup: true, launchedAsLoginItem: false), .onboarding)
    }
}
