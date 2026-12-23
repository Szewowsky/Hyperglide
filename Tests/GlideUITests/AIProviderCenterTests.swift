import AppKit
import os
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

final class InMemoryAPIKeyStorage: APIKeyStorage {
    private var entries: [String: (value: String, binding: KeyBinding)] = [:]

    func readValue(account: String) -> KeychainStore.ReadResult {
        guard let entry = entries[account] else { return .notFound }
        return .found(entry.value, .bound(entry.binding))
    }

    func lookUp(account: String) -> KeychainStore.Presence {
        guard let entry = entries[account] else { return .absent }
        return .present(.bound(entry.binding))
    }

    func save(_ value: String, binding: KeyBinding, account: String) -> Bool {
        entries[account] = (value, binding)
        return true
    }

    func bind(_ binding: KeyBinding, account: String) -> Bool {
        guard let existing = entries[account] else { return false }
        entries[account] = (existing.value, binding)
        return true
    }

    func delete(account: String) -> Bool {
        entries.removeValue(forKey: account) != nil
    }
}

@MainActor
private final class AIProviderTestPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .granted }
    func request(_ kind: PermissionKind) async -> PermissionState { .granted }
    func openSystemSettings(_ kind: PermissionKind) {}
}

@MainActor
private final class AIProviderTestRegistrar: HotKeyRegistrar {
    final class Registration: HotKeyRegistration {
        func unregister() {}
    }

    func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                  onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? {
        Registration()
    }
}

@MainActor
private final class SpyCatalogPanelDelegate: PanelDelegate {
    let settings: AppSettings
    var requestedTargets: [SettingsAITarget] = []

    init(settings: AppSettings) {
        self.settings = settings
    }

    func panelSubmitted(_ text: String) {}
    func panelRequestedStop() {}
    func panelToggledVoice() {}
    func panelCancelledVoice() {}
    func panelRequestedNewConversation() {}
    func panelRequestedSettings() {}
    func panelRequestedAISetup(target: SettingsAITarget) { requestedTargets.append(target) }
    func panelSelectedModel(_ modelID: String) { settings.activateAI(model: modelID) }
}

@MainActor
final class AIProviderCenterTests: XCTestCase {
    private var suites: [String] = []
    private var previousKeychain = true

    override func setUp() {
        super.setUp()
        previousKeychain = APIKeyStore.shared.usesKeychain
        APIKeyStore.shared.usesKeychain = false
    }

    override func tearDown() {
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        APIKeyStore.shared.usesKeychain = previousKeychain
        L10n.setSelection(.system)
        AppLocalization.shared.resetToSystem()
        super.tearDown()
    }

    private func makeDefaults(label: String = "ai-center") -> UserDefaults {
        let suite = "app.hyperglide.tests.\(label).\(UUID().uuidString)"
        suites.append(suite)
        let defaults = InMemoryDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeIsolatedKeyStore(settings: AppSettings) -> APIKeyStore {
        APIKeyStore(
            storage: InMemoryAPIKeyStorage(),
            allowsEnvironment: false,
            environment: { [:] },
            address: { [weak settings] in settings?.keyAddress(for: $0) }
        )
    }

    func testCleanProfileDoesNotScanAllServicesAndExpandsCatalog() {
        let defaults = makeDefaults(label: "clean-hub")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let keys = makeIsolatedKeyStore(settings: settings)

        let testCount = OSAllocatedUnfairLock(initialState: 0)
        let listCount = OSAllocatedUnfairLock(initialState: 0)
        let claudeCheckCount = OSAllocatedUnfairLock(initialState: 0)
        let claude = UIClaudeStatusModel {
            claudeCheckCount.withLock { $0 += 1 }
            return ClaudeStatus()
        }
        let providerState = UIProviderSetupState(
            testConnection: { _ in
                testCount.withLock { $0 += 1 }
                return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
            },
            listProviderModels: { _, _ in
                listCount.withLock { $0 += 1 }
                return ["m1"]
            }
        )

        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            providerState: providerState,
            codexStatusProvider: { nil }
        )

        XCTAssertTrue(center.isCatalogExpanded)
        XCTAssertNil(center.activeEntry)
        XCTAssertTrue(center.otherConnectionEntries.isEmpty)
        XCTAssertEqual(testCount.withLock { $0 }, 0)
        XCTAssertEqual(listCount.withLock { $0 }, 0)
        XCTAssertEqual(claudeCheckCount.withLock { $0 }, 0)
    }

    func testInspectingProvidersNeverSwitchesOrActivatesLiveConnection() {
        let defaults = makeDefaults(label: "browse-no-switch")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let claude = UIClaudeStatusModel {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
        }
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            providerState: UIProviderSetupState(openCodeSignIn: { .absent }),
            codexStatusProvider: { nil }
        )

        XCTAssertEqual(center.activeEntry?.id, AppSettings.claudeProviderID)
        XCTAssertFalse(center.isCatalogExpanded)

        for providerID in ["openai", "ollama", "opencode", "codex", "custom-openai", "anthropic"] {
            center.inspectProvider(providerID)
            XCTAssertEqual(center.inspectedProviderID, providerID)
            XCTAssertFalse(center.hasUnsavedChanges, "Merely visiting \(providerID) must not dirty draft")
            XCTAssertEqual(settings.model, "sonnet")
            XCTAssertEqual(settings.providerID, AppSettings.claudeProviderID)
            XCTAssertTrue(settings.isAIActivated)
            XCTAssertNil(center.pendingDiscardAction)
        }
    }

    func testSavingInactiveProviderPersistsConfigWithoutSwitchingActiveModelAndRespectsBusyLock() throws {
        let defaults = makeDefaults(label: "save-inactive")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let claude = UIClaudeStatusModel {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
        }

        var busyProvider: String? = "claude"
        settings.isConnectionInUse = { $0 == busyProvider }

        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            codexStatusProvider: { nil }
        )

        center.inspectProvider("custom-openai")
        center.providerState.baseURLDraft = "https://llm.example.com/v1"
        center.draftSettings.model = "custom-openai/qwen3-32b"
        center.draftSettings.setImageMode(.never, for: .customOpenAI)
        XCTAssertTrue(center.hasUnsavedChanges)

        // Saving an inactive provider is allowed even while Claude is busy, and does NOT switch active model.
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.providerID, "claude")
        XCTAssertEqual(settings.providerBaseURLs["custom-openai"], "https://llm.example.com/v1")
        XCTAssertEqual(settings.lastModel(for: .customOpenAI), "qwen3-32b")
        XCTAssertEqual(settings.imageMode(for: .customOpenAI), .never)
        XCTAssertTrue(center.otherConnectionEntries.contains(where: { $0.id == "custom-openai" }))

        // Activating the new provider while Claude is busy is blocked.
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("provider.key.in_use"))
        XCTAssertEqual(settings.model, "sonnet")

        // Once Claude is idle, retrying without the required remote key clears the stale busy error and
        // surfaces the missing-key blocker instead of bypassing validation.
        busyProvider = nil
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertNotEqual(center.saveError, L10n.tr("provider.key.in_use"))
        XCTAssertNotNil(center.saveError)
        XCTAssertEqual(settings.model, "sonnet")

        // Saving a synthetic key bound to the custom endpoint satisfies readiness and activates custom-openai.
        let customAddress = try XCTUnwrap(URL(string: "https://llm.example.com/v1"))
        XCTAssertEqual(keys.save("sk-custom-synthetic", for: "custom-openai", address: customAddress), .done)
        XCTAssertTrue(center.canActivateInspectedProvider)
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertNil(center.saveError)
        XCTAssertEqual(settings.model, "custom-openai/qwen3-32b")
        XCTAssertEqual(settings.providerID, "custom-openai")
    }

    func testControllerDraftGuardsProgrammaticCloseSectionSwitchAndBarReentryAndCancelsOperations() async throws {
        let defaults = makeDefaults(label: "discard-guards")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)

        // Each stand-in says when it really started (a request is checked once more before it goes out), then waits
        // until it is cancelled.
        let testStarted = OSAllocatedUnfairLock(initialState: false)
        let listStarted = OSAllocatedUnfairLock(initialState: false)
        let testCancelled = OSAllocatedUnfairLock(initialState: false)
        let listCancelled = OSAllocatedUnfairLock(initialState: false)
        let providerState = UIProviderSetupState(
            testConnection: { _ in
                testStarted.withLock { $0 = true }
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { testCancelled.withLock { $0 = true } }
                return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "late")
            },
            listProviderModels: { _, _ in
                listStarted.withLock { $0 = true }
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { listCancelled.withLock { $0 = true } }
                return ["gpt-5.4-mini"]
            }
        )

        let controller = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true) },
            permissions: AIProviderTestPermissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: AIProviderTestRegistrar()),
            keys: keys,
            codexStatusProvider: { nil },
            makeProviderState: { providerState },
            autosavesFrame: false
        )
        let window = controller.windowForTesting
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer { controller.forceCloseForTesting() }

        // Direct navigation to a provider reuses the single window without multiplying windows.
        controller.navigateToAI(.provider("openai"))
        XCTAssertEqual(controller.selectedSection, .ai)
        XCTAssertEqual(controller.inspectedAIProviderID, "openai")
        XCTAssertFalse(controller.hasUnsavedAIDraft)

        // Start a draft edit + secret draft + in-flight operations.
        controller.aiCenterForTesting.providerState.keyDraft = "sk-synthetic-draft"
        controller.aiCenterForTesting.providerState.customModel = "gpt-5.4-custom"
        controller.aiCenterForTesting.providerState.test(
            HTTPModelConfig(backend: .openAI, baseURL: ModelPreset.openai.baseURL, model: "gpt-5.4-mini", systemPrompt: "")
        )
        controller.aiCenterForTesting.providerState.refreshModels(
            HTTPModelConfig(backend: .openAI, baseURL: ModelPreset.openai.baseURL, model: "gpt-5.4-mini", systemPrompt: ""),
            modelsURL: nil
        )
        // Both really started before anything is discarded: only then does the discard have something to cancel.
        await waitUntil { testStarted.withLock { $0 } && listStarted.withLock { $0 } }
        XCTAssertTrue(controller.hasUnsavedAIDraft)

        // 1. Section switch asks for confirmation instead of losing draft.
        controller.selectSection(.voice)
        XCTAssertEqual(controller.selectedSection, .ai)
        XCTAssertEqual(controller.pendingAIDiscardAction, .switchSection(.voice))
        controller.aiCenterForTesting.cancelDiscard()
        XCTAssertNil(controller.pendingAIDiscardAction)
        XCTAssertEqual(controller.aiCenterForTesting.providerState.keyDraft, "sk-synthetic-draft")

        // 2. Re-entry from command bar to another provider asks for confirmation and keeps draft if cancelled.
        controller.navigateToAI(.provider("ollama"))
        XCTAssertEqual(controller.pendingAIDiscardAction, .navigateAI(.provider("ollama")))
        XCTAssertEqual(controller.inspectedAIProviderID, "openai")
        controller.aiCenterForTesting.cancelDiscard()
        XCTAssertEqual(controller.inspectedAIProviderID, "openai")

        // 2b. The bar asks for the provider being edited again: asked too, and Keep editing keeps the typed key and
        // the running requests.
        controller.navigateToAI(.provider("openai"))
        XCTAssertEqual(controller.pendingAIDiscardAction, .navigateAI(.provider("openai")))
        controller.aiCenterForTesting.cancelDiscard()
        XCTAssertEqual(controller.inspectedAIProviderID, "openai")
        XCTAssertEqual(controller.aiCenterForTesting.providerState.keyDraft, "sk-synthetic-draft")
        XCTAssertTrue(controller.aiCenterForTesting.providerState.testing)
        XCTAssertTrue(controller.aiCenterForTesting.providerState.refreshing)

        // 3. Programmatic close() AND windowShouldClose both require confirmation when draft is dirty.
        XCTAssertFalse(controller.requestClose())
        XCTAssertEqual(controller.pendingAIDiscardAction, .closeWindow)
        controller.aiCenterForTesting.cancelDiscard()
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(controller.pendingAIDiscardAction, .closeWindow)

        // Confirming discard clears secret/custom drafts, cancels tasks, and switches/closes.
        controller.aiCenterForTesting.confirmDiscard()
        for _ in 0..<50 where !(testCancelled.withLock { $0 } && listCancelled.withLock { $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(controller.pendingAIDiscardAction)
        XCTAssertFalse(controller.hasUnsavedAIDraft)
        XCTAssertEqual(controller.aiCenterForTesting.providerState.keyDraft, "")
        XCTAssertEqual(controller.aiCenterForTesting.providerState.customModel, "")
        XCTAssertFalse(controller.aiCenterForTesting.providerState.testing)
        XCTAssertFalse(controller.aiCenterForTesting.providerState.refreshing)
        XCTAssertTrue(testCancelled.withLock { $0 })
        XCTAssertTrue(listCancelled.withLock { $0 })
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testClaudePathIsIncludedInDraftAndRevertedOnDiscard() {
        let defaults = makeDefaults(label: "claude-path-draft")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.claudePath = "/usr/local/bin/claude"
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let claude = UIClaudeStatusModel {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true)
        }
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            codexStatusProvider: { nil }
        )

        center.inspectProvider(AppSettings.claudeProviderID)
        XCTAssertFalse(center.hasUnsavedChanges)

        center.setDraftClaudePath("/opt/homebrew/bin/claude")
        XCTAssertTrue(center.hasUnsavedChanges)
        XCTAssertEqual(settings.claudePath, "/usr/local/bin/claude")

        center.requestBackToHub()
        XCTAssertEqual(center.pendingDiscardAction, .backToHub)
        center.confirmDiscard()
        XCTAssertNil(center.inspectedProviderID)
        XCTAssertEqual(settings.claudePath, "/usr/local/bin/claude")
    }

    /// Where this test writes its PNG previews: only when `GLIDE_AI_CENTER_PREVIEWS` names a folder (CI points it at
    /// the runner's temporary folder). Unset or empty writes nothing.
    private func aiCenterPreviewFolder() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["GLIDE_AI_CENTER_PREVIEWS"], !path.isEmpty else { return nil }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Renders the window's real content with the app's own snapshot code and checks the PNG it wrote.
    private func exportPreview(of window: NSWindow, size: NSSize, named name: String, to folder: URL?) throws {
        guard let folder else { return }
        let file = folder.appendingPathComponent(name)
        let report = window.uiDebugSnapshot(to: file)
        XCTAssertTrue(report.hasPrefix("window "), "Snapshot \(name) failed: \(report)")
        let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)), "Unreadable PNG \(name)")
        XCTAssertGreaterThanOrEqual(rep.pixelsWide, Int(size.width), name)
        XCTAssertGreaterThanOrEqual(rep.pixelsHigh, Int(size.height), name)
    }

    /// Whether an element VoiceOver reads as `label` lies wholly inside the window's content, so a preview of the window
    /// shows it (a row scrolled away or cut off by the window's edge doesn't count).
    private func isInFrame(_ label: String, of window: NSWindow) -> Bool {
        guard let content = window.contentView else { return false }
        var seen = Set<ObjectIdentifier>()
        var found = false
        func visit(_ object: NSObject) {
            guard !found, seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            let text = read("accessibilityLabel")
            if (text as? String ?? (text as? NSAttributedString)?.string) == label,
               let screen = (read("accessibilityFrame") as? NSValue)?.rectValue, screen.width > 0, screen.height > 0,
               content.bounds.insetBy(dx: -1, dy: -1).contains(content.convert(window.convertFromScreen(screen), from: nil)) {
                found = true
                return
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            if let view = object as? NSView { view.subviews.forEach(visit) }
        }
        visit(content)
        return found
    }

    func testSharedDetailAndHubExposePLENAndVoiceOverInSmallAndDefaultLayouts() async throws {
        let previewFolder = try aiCenterPreviewFolder()
        for (lang, expectedCatalogTitle, expectedCatalogSubtitle, expectedBackTitle, expectedSaveLabel) in [
            (
                InterfaceLanguage.polish,
                "Dodaj dostawcę",
                L10n.tr("provider.center.add_provider.subtitle", language: .polish),
                "Wstecz",
                "Zapisz i używaj"
            ),
            (
                InterfaceLanguage.english,
                "Add provider",
                L10n.tr("provider.center.add_provider.subtitle", language: .english),
                "Back",
                "Save & use"
            ),
        ] {
            let defaults = makeDefaults(label: "a11y-\(lang.rawValue)")
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.activateAI(model: "openai/gpt-5.4-mini")
            let keys = makeIsolatedKeyStore(settings: settings)
            XCTAssertEqual(
                keys.save("sk-synthetic", for: "openai", address: settings.keyAddress(for: .openai)),
                .done
            )

            let claude = UIClaudeStatusModel {
                ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true)
            }
            // No server: the Ollama card's list (asked for explicitly below) is empty, and nothing is ever tested.
            let testCount = OSAllocatedUnfairLock(initialState: 0)
            let center = AIProviderCenterState(
                liveSettings: settings,
                keys: keys,
                claude: claude,
                providerState: UIProviderSetupState(
                    testConnection: { _ in
                        testCount.withLock { $0 += 1 }
                        return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
                    },
                    listProviderModels: { _, _ in [] },
                    openCodeSignIn: { .absent }
                ),
                codexStatusProvider: { nil }
            )
            center.isCatalogExpanded = true

            // For the -connections preview: a profile with no AI chosen yet (no active card above the list) and one
            // inactive service known only by an address the user entered. No key, CLI, account or request.
            let listSettings = AppSettings(defaults: makeDefaults(label: "a11y-list-\(lang.rawValue)"), preferredLanguages: ["en-US"])
            listSettings.interfaceLanguage = lang
            XCTAssertTrue(listSettings.setBaseURL("http://localhost:11434", for: .ollama))
            let listClaude = UIClaudeStatusModel { ClaudeStatus() }
            let listCenter = AIProviderCenterState(
                liveSettings: listSettings,
                keys: makeIsolatedKeyStore(settings: listSettings),
                claude: listClaude,
                providerState: UIProviderSetupState(
                    testConnection: { _ in
                        testCount.withLock { $0 += 1 }
                        return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
                    },
                    listProviderModels: { _, _ in [] },
                    openCodeSignIn: { .absent }
                ),
                codexStatusProvider: { nil }
            )
            listCenter.isCatalogExpanded = false
            XCTAssertEqual(listCenter.otherConnectionEntries.map(\.id), ["ollama"])

            // Both real window sizes: 640×500 (minimum) and 860×660 (default).
            for size in [SettingsWindowController.minimumContentSize, SettingsWindowController.defaultContentSize] {
                let nav = SettingsNavigationModel(initialSection: .ai)
                let permissions = UIPermissionMonitor(permissions: AIProviderTestPermissions())
                let view = SettingsView(
                    settings: settings,
                    permissions: permissions,
                    claude: claude,
                    audioDevices: AudioInputDeviceCatalog(),
                    shortcuts: ShortcutCenter(settings: settings, registrar: AIProviderTestRegistrar()),
                    loginItem: LoginItemController(service: InertLoginItemService()),
                    navigation: nav,
                    aiCenter: center
                )
                .environment(\.colorScheme, .dark)

                let host = NSHostingView(rootView: view)
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(
                    contentRect: host.frame,
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                // Same appearance as the real Settings window, so the preview's background matches it.
                window.appearance = NSAppearance(named: .darkAqua)
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.isReleasedWhenClosed = false
                window.contentView = host
                let previewStem = "ai-center-\(lang == .polish ? "pl" : "en")-\(Int(size.width))x\(Int(size.height))"
                /// Another real view in a window of this size, set up like `window` (for a preview of what the form
                /// shows below its fold).
                func previewWindow<Content: View>(_ content: Content) -> (NSHostingView<Content>, NSWindow) {
                    let previewHost = NSHostingView(rootView: content)
                    previewHost.frame = NSRect(origin: .zero, size: size)
                    let previewWindow = NSWindow(contentRect: previewHost.frame, styleMask: [.titled], backing: .buffered,
                                                 defer: false)
                    previewWindow.appearance = NSAppearance(named: .darkAqua)
                    previewWindow.alphaValue = 0
                    previewWindow.ignoresMouseEvents = true
                    previewWindow.isReleasedWhenClosed = false
                    previewWindow.contentView = previewHost
                    return (previewHost, previewWindow)
                }
                // An empty list's card: its header says so, next to the instruction, and no longer "Checking…".
                let emptyHeader = L10n.tr("provider.detail.status.empty_list", language: lang.resolved())
                let checkingText = L10n.tr("provider.detail.status.checking", language: lang.resolved())
                func showsEmptyList(_ instruction: String) -> Bool {
                    host.layoutSubtreeIfNeeded()
                    let texts = AccessibleTexts.all(in: window)
                    return texts.contains { $0.contains(emptyHeader) } && texts.contains { $0.contains(instruction) }
                        && !texts.contains { $0.contains(checkingText) }
                }
                defer {
                    window.close()
                    AccessibleTexts.enable(false)
                }

                AccessibleTexts.enable(true)
                host.layoutSubtreeIfNeeded()
                _ = AccessibleTexts.all(in: window)
                try await Task.sleep(for: .milliseconds(50))

                let hubTexts = AccessibleTexts.all(in: window)
                let combinedCatalogTitle = "\(expectedCatalogTitle), \(expectedCatalogSubtitle)"
                XCTAssertTrue(
                    hubTexts.contains(expectedCatalogTitle) || hubTexts.contains(combinedCatalogTitle),
                    "Missing '\(expectedCatalogTitle)' or '\(combinedCatalogTitle)' in \(hubTexts)"
                )
                XCTAssertTrue(hubTexts.contains { $0.contains("OpenAI") }, "Missing OpenAI in \(hubTexts)")
                XCTAssertTrue(center.isCatalogExpanded)
                XCTAssertNil(center.inspectedProviderID)
                try exportPreview(of: window, size: size, named: "\(previewStem)-catalog.png", to: previewFolder)

                // Open shared detail panel on active OpenAI provider and verify required labels & actions.
                center.inspectProvider("openai")
                host.layoutSubtreeIfNeeded()
                _ = AccessibleTexts.all(in: window)
                try await Task.sleep(for: .milliseconds(50))
                let detailTexts = AccessibleTexts.all(in: window)
                XCTAssertTrue(detailTexts.contains(expectedBackTitle), "Missing '\(expectedBackTitle)' in \(detailTexts)")
                XCTAssertTrue(detailTexts.contains(expectedSaveLabel), "Missing '\(expectedSaveLabel)' in \(detailTexts)")
                XCTAssertTrue(detailTexts.contains("gpt-5.4-mini"), "Missing model label in \(detailTexts)")
                XCTAssertEqual(center.inspectedProviderID, "openai")
                try exportPreview(of: window, size: size, named: "\(previewStem)-detail.png", to: previewFolder)

                // Back to the catalog, then the Ollama card: its list asked for explicitly comes back empty, which
                // shows the empty-list instruction and allows no use; nothing is tested or activated.
                center.requestBackToHub()
                center.inspectProvider("ollama")
                center.providerState.refreshDraftModels(for: .ollama, settings: center.draftSettings, keys: keys)
                await waitUntil { center.providerState.listServer != nil && !center.providerState.refreshing }
                XCTAssertEqual(center.providerState.localModelAvailability(for: .ollama, settings: center.draftSettings),
                               .emptyList)
                let refreshTitle = L10n.tr("provider.ui.refresh_models", language: lang.resolved())
                let emptyListText = L10n.tr("provider.local.empty_list.ollama", language: lang.resolved())
                // Until the header and the instruction are on screen and "Checking…" is gone (bounded), not for a fixed time.
                await waitUntil { showsEmptyList(emptyListText) }
                let ollamaTexts = AccessibleTexts.all(in: window)
                XCTAssertTrue(ollamaTexts.contains(refreshTitle), "Missing '\(refreshTitle)' in \(ollamaTexts)")
                // The default model isn't on the (empty) list: no label shows it as the chosen one. A longer
                // instruction that names it as an example is fine.
                XCTAssertFalse(ollamaTexts.contains(ModelPreset.ollama.defaultModel),
                               "'\(ModelPreset.ollama.defaultModel)' shown as chosen in \(ollamaTexts)")
                XCTAssertTrue(ollamaTexts.contains { $0.contains(emptyListText) }, "Missing '\(emptyListText)' in \(ollamaTexts)")
                XCTAssertFalse(center.canActivateInspectedProvider)
                XCTAssertEqual(testCount.withLock { $0 }, 0)
                XCTAssertEqual(settings.model, "openai/gpt-5.4-mini")
                XCTAssertTrue(showsEmptyList(emptyListText), "Ollama: '\(emptyHeader)' and the instruction without '\(checkingText)'")
                try exportPreview(of: window, size: size, named: "\(previewStem)-ollama-empty.png", to: previewFolder)

                // The OpenCode card the same way: opening runs nothing, an empty list asked for explicitly shows its
                // instruction next to Refresh models and allows no use.
                center.requestBackToHub()
                center.inspectProvider("opencode")
                XCTAssertEqual(center.providerState.localModelAvailability(for: .opencode, settings: center.draftSettings),
                               .notChecked)
                center.providerState.refreshDraftModels(for: .opencode, settings: center.draftSettings, keys: keys)
                await waitUntil { center.providerState.listServer != nil && !center.providerState.refreshing }
                XCTAssertEqual(center.providerState.localModelAvailability(for: .opencode, settings: center.draftSettings),
                               .emptyList)
                let openCodeEmptyText = L10n.tr("provider.opencode.empty_list", language: lang.resolved())
                await waitUntil { showsEmptyList(openCodeEmptyText) }
                let openCodeTexts = AccessibleTexts.all(in: window)
                XCTAssertTrue(openCodeTexts.contains(refreshTitle), "Missing '\(refreshTitle)' in \(openCodeTexts)")
                XCTAssertTrue(openCodeTexts.contains { $0.contains(openCodeEmptyText) },
                              "Missing '\(openCodeEmptyText)' in \(openCodeTexts)")
                XCTAssertFalse(center.canActivateInspectedProvider)
                XCTAssertEqual(testCount.withLock { $0 }, 0)
                XCTAssertEqual(settings.model, "openai/gpt-5.4-mini")
                XCTAssertTrue(showsEmptyList(openCodeEmptyText), "OpenCode: '\(emptyHeader)' and the instruction without '\(checkingText)'")
                try exportPreview(of: window, size: size, named: "\(previewStem)-opencode-empty.png", to: previewFolder)

                // The list of connections with an inactive service known only by an address the user entered (no key,
                // CLI, account or request): with the catalog folded its row is near the top, with "Hide from list".
                center.requestBackToHub()
                XCTAssertTrue(settings.setBaseURL("http://localhost:11434", for: .ollama))
                center.isCatalogExpanded = false
                let ollamaTitle = ModelPreset.ollama.localizedTitle
                let otherTitle = L10n.tr("provider.center.other_connections", language: lang.resolved())
                let configuredBadge = L10n.tr("provider.status.configured", language: lang.resolved())
                let hideLabel = L10n.format("provider.center.action.hide.a11y", language: lang.resolved(), ollamaTitle)
                let ollamaEntry = try XCTUnwrap(ProviderCatalog.entry(id: "ollama"))
                XCTAssertEqual(center.otherConnectionEntries.map(\.id), ["ollama"])
                XCTAssertEqual(center.rowStatus(for: ollamaEntry).badgeText, configuredBadge)
                await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return AccessibleTexts.all(in: window).contains(hideLabel)
                }
                let connectionTexts = AccessibleTexts.all(in: window)
                XCTAssertTrue(connectionTexts.contains(otherTitle), "Missing '\(otherTitle)' in \(connectionTexts)")
                XCTAssertTrue(connectionTexts.contains { $0.contains(ollamaTitle) && $0.contains(configuredBadge) },
                              "Missing the Ollama row in \(connectionTexts)")
                XCTAssertTrue(connectionTexts.contains(hideLabel), "Missing '\(hideLabel)' in \(connectionTexts)")
                // Below an active card the row may lie under the fold of the smallest window. The preview shows the same
                // Settings form for the profile without active AI, where the row and "Hide from list" are in the frame.
                let (listHost, listWindow) = previewWindow(SettingsView(
                    settings: listSettings,
                    permissions: UIPermissionMonitor(permissions: AIProviderTestPermissions()),
                    claude: listClaude,
                    audioDevices: AudioInputDeviceCatalog(),
                    shortcuts: ShortcutCenter(settings: listSettings, registrar: AIProviderTestRegistrar()),
                    loginItem: LoginItemController(service: InertLoginItemService()),
                    navigation: SettingsNavigationModel(initialSection: .ai),
                    aiCenter: listCenter
                ).environment(\.colorScheme, .dark))
                defer { listWindow.close() }
                await waitUntil {
                    listHost.layoutSubtreeIfNeeded()
                    return isInFrame(hideLabel, of: listWindow)
                }
                XCTAssertTrue(AccessibleTexts.all(in: listWindow).contains { $0.contains(ollamaTitle) && $0.contains(configuredBadge) },
                              "Missing the Ollama row in the -connections preview")
                XCTAssertTrue(isInFrame(hideLabel, of: listWindow), "'\(hideLabel)' outside the -connections preview")
                try exportPreview(of: listWindow, size: size, named: "\(previewStem)-connections.png", to: previewFolder)

                // Hidden: gone from the list (and both bars), still in the full catalog, with Restore. Nothing else
                // of it changes.
                XCTAssertTrue(center.hideProvider("ollama"))
                XCTAssertTrue(center.otherConnectionEntries.isEmpty)
                XCTAssertFalse(settings.modelMenuSections(keys: keys, codexInstalled: false).contains { $0.id == "ollama" })
                XCTAssertEqual(settings.providerBaseURLs["ollama"], "http://localhost:11434")
                center.isCatalogExpanded = true
                let hiddenBadge = L10n.tr("provider.status.hidden", language: lang.resolved())
                let restoreLabel = L10n.format("provider.center.action.restore.a11y", language: lang.resolved(), ollamaTitle)
                await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return AccessibleTexts.all(in: window).contains(restoreLabel)
                }
                let hiddenTexts = AccessibleTexts.all(in: window)
                XCTAssertFalse(hiddenTexts.contains(otherTitle), "The list of connections is empty: \(hiddenTexts)")
                XCTAssertFalse(hiddenTexts.contains(hideLabel), "Hidden, yet offered for hiding: \(hiddenTexts)")
                XCTAssertTrue(hiddenTexts.contains { $0.contains(ollamaTitle) && $0.contains(hiddenBadge) },
                              "Missing the hidden Ollama row in \(hiddenTexts)")
                XCTAssertTrue(hiddenTexts.contains(restoreLabel), "Missing '\(restoreLabel)' in \(hiddenTexts)")
                // In the form the catalog lies below the fold, so its top would repeat -catalog.png. The preview shows the
                // catalog view itself (the one Settings and setup use) from the top, with its first service, Codex, hidden
                // too: found by its program's files only (a stand-in), then hidden like Ollama.
                settings.cliInstallCheck = { $0 == ModelPreset.codex.id }
                XCTAssertTrue(center.hideProvider(ModelPreset.codex.id))
                let codexTitle = ModelPreset.codex.localizedTitle
                let codexRestore = L10n.format("provider.center.action.restore.a11y", language: lang.resolved(), codexTitle)
                let (catalogHost, catalogWindow) = previewWindow(AIProviderCatalogView(center: center, onSelectProvider: { _ in })
                    .padding(16)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .background(SettingsTheme.canvas)
                    .environment(\.colorScheme, .dark))
                defer { catalogWindow.close() }
                await waitUntil {
                    catalogHost.layoutSubtreeIfNeeded()
                    return isInFrame(codexRestore, of: catalogWindow)
                }
                let catalogTexts = AccessibleTexts.all(in: catalogWindow)
                XCTAssertTrue(catalogTexts.contains { $0.contains(codexTitle) && $0.contains(hiddenBadge) },
                              "Missing the hidden Codex row in \(catalogTexts)")
                XCTAssertTrue(catalogTexts.contains(restoreLabel), "Missing '\(restoreLabel)' in \(catalogTexts)")
                XCTAssertTrue(isInFrame(codexRestore, of: catalogWindow), "'\(codexRestore)' outside the -hidden preview")
                try exportPreview(of: catalogWindow, size: size, named: "\(previewStem)-hidden.png", to: previewFolder)
                center.restoreProvider(ModelPreset.codex.id)
                XCTAssertFalse(settings.isProviderHidden(ModelPreset.codex.id))
                settings.cliInstallCheck = { _ in false }
                XCTAssertEqual(testCount.withLock { $0 }, 0)
                XCTAssertEqual(settings.model, "openai/gpt-5.4-mini")

                // Restored, then the address goes, so the next size and language start as this one did.
                center.restoreProvider("ollama")
                XCTAssertFalse(settings.isProviderHidden("ollama"))
                XCTAssertTrue(settings.setBaseURL("", for: .ollama))

                // The next size or language starts from the catalog again.
                center.requestBackToHub()
                XCTAssertNil(center.inspectedProviderID)
                XCTAssertTrue(center.isCatalogExpanded)
            }
        }
    }

    private struct AccessibleLayoutNode {
        let role: String?
        let label: String?
        let title: String?
        let value: String?
        let help: String?
        let frame: NSRect

        func matchesText(_ expected: String) -> Bool {
            label == expected || title == expected || value == expected
        }
    }

    /// Collects accessibility nodes with positive frames in `window` coordinates (bottom-left origin,
    /// `y` increasing upward, independent of `NSHostingView.isFlipped`).
    private func accessibleLayoutNodes(in window: NSWindow) -> [AccessibleLayoutNode] {
        guard let content = window.contentView else { return [] }
        var seen = Set<ObjectIdentifier>()
        var nodes: [AccessibleLayoutNode] = []
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            func read(_ name: String) -> Any? {
                object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
            }
            func readString(_ name: String) -> String? {
                let value = read(name)
                return value as? String ?? (value as? NSAttributedString)?.string
            }
            if let screenRect = (read("accessibilityFrame") as? NSValue)?.rectValue,
               screenRect.width > 0, screenRect.height > 0 {
                let frame = window.convertFromScreen(screenRect)
                nodes.append(AccessibleLayoutNode(
                    role: readString("accessibilityRole"),
                    label: readString("accessibilityLabel"),
                    title: readString("accessibilityTitle"),
                    value: readString("accessibilityValue"),
                    help: readString("accessibilityHelp"),
                    frame: frame
                ))
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            if let view = object as? NSView { view.subviews.forEach(visit) }
        }
        visit(content)
        return nodes
    }

    /// Finds the main grouped `Form` scroll view in the right-hand detail pane (excluding smaller inner editors).
    private func detailFormScrollView(in window: NSWindow, sidebarWidth: CGFloat) -> NSScrollView? {
        guard let content = window.contentView else { return nil }
        var candidates: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let scrollView = view as? NSScrollView {
                let frame = scrollView.convert(scrollView.bounds, to: nil)
                if frame.minX >= sidebarWidth - 1, frame.width >= 200, frame.height >= 200 {
                    candidates.append(scrollView)
                }
            }
            view.subviews.forEach(visit)
        }
        visit(content)
        return candidates.max(by: { $0.bounds.height < $1.bounds.height })
    }

    /// Verifies equal seven-row sidebar rhythm (with separate footer), aligned AI section headers and cards,
    /// spacing below the tab description and privacy note, wrapped descriptions, visible "Configure"/"Konfiguruj"
    /// actions, and scrolling across PL/EN and 640×500 / 860×660 offscreen snapshots with synthetic Claude Code
    /// active and Codex as a second connection (touching no live services, keys, or accounts).
    func testSettingsLayoutSpacingWithActiveClaudeAndCodexAcrossLanguagesAndSizes() async throws {
        let previewFolder = try aiCenterPreviewFolder()
        let sizes = [SettingsWindowController.minimumContentSize, SettingsWindowController.defaultContentSize]

        for lang in [InterfaceLanguage.polish, InterfaceLanguage.english] {
            let resolved = lang.resolved()
            let langCode = lang == .polish ? "pl" : "en"
            let defaults = makeDefaults(label: "settings-spacing-\(langCode)")
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            settings.claudePath = "/usr/local/bin/claude"
            settings.activateAI(model: "sonnet")
            settings.cliInstallCheck = { $0 == ModelPreset.codex.id }
            let keys = makeIsolatedKeyStore(settings: settings)

            let testCount = OSAllocatedUnfairLock(initialState: 0)
            let listCount = OSAllocatedUnfairLock(initialState: 0)
            let claudeCheckCount = OSAllocatedUnfairLock(initialState: 0)
            let claude = UIClaudeStatusModel {
                claudeCheckCount.withLock { $0 += 1 }
                return ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true, authMethod: "claude.ai")
            }
            let center = AIProviderCenterState(
                liveSettings: settings,
                keys: keys,
                claude: claude,
                providerState: UIProviderSetupState(
                    testConnection: { _ in
                        testCount.withLock { $0 += 1 }
                        return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
                    },
                    listProviderModels: { _, _ in
                        listCount.withLock { $0 += 1 }
                        return []
                    },
                    openCodeSignIn: { .absent }
                ),
                codexStatusProvider: { nil }
            )

            XCTAssertEqual(center.activeEntry?.id, AppSettings.claudeProviderID)
            XCTAssertEqual(center.otherConnectionEntries.map(\.id), [ModelPreset.codex.id])
            XCTAssertFalse(center.isCatalogExpanded)

            let claudeEntry = try XCTUnwrap(ProviderCatalog.entry(id: AppSettings.claudeProviderID))
            let codexEntry = try XCTUnwrap(ProviderCatalog.entry(id: ModelPreset.codex.id))
            let claudeStatus = center.rowStatus(for: claudeEntry)
            let codexStatus = center.rowStatus(for: codexEntry)
            let claudeRowLabel = "\(claudeEntry.localizedTitle), \(claudeStatus.badgeText)"
            let codexRowLabel = "\(codexEntry.localizedTitle), \(codexStatus.badgeText)"
            let configureTitle = L10n.tr("provider.center.action.configure", language: resolved)
            let hideCodexLabel = L10n.format("provider.center.action.hide.a11y", language: resolved, codexEntry.localizedTitle)
            let aiSubtitle = L10n.tr("settings.section.ai.subtitle", language: resolved)
            let activeHeader = L10n.tr("provider.center.active_connection", language: resolved)
            let otherHeader = L10n.tr("provider.center.other_connections", language: resolved)
            let instructionsHeader = L10n.tr("settings.ai.custom_instructions", language: resolved)
            let claudeFooter = L10n.tr("settings.ai.claude_footer", language: resolved)
            let licensesLabel = L10n.tr("settings.sidebar.licenses", language: resolved)
            let doneLabel = L10n.tr("settings.sidebar.done", language: resolved)
            let sectionTitles = SettingsSection.allCases.map(\.title)

            for size in sizes {
                let compact = size.width < SettingsView.compactWidth
                let sidebarWidth = SettingsSidebarView.width(compact: compact)
                let place = "\(langCode) \(Int(size.width))x\(Int(size.height))"
                let previewStem = "settings-spacing-\(langCode)-\(Int(size.width))x\(Int(size.height))"

                let nav = SettingsNavigationModel(initialSection: .ai)
                let permissions = UIPermissionMonitor(permissions: AIProviderTestPermissions())
                let view = SettingsView(
                    settings: settings,
                    permissions: permissions,
                    claude: claude,
                    audioDevices: AudioInputDeviceCatalog(),
                    shortcuts: ShortcutCenter(settings: settings, registrar: AIProviderTestRegistrar()),
                    loginItem: LoginItemController(service: InertLoginItemService()),
                    navigation: nav,
                    aiCenter: center
                )
                .environment(\.colorScheme, .dark)

                let host = NSHostingView(rootView: view)
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(
                    contentRect: host.frame,
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.appearance = NSAppearance(named: .darkAqua)
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer {
                    window.close()
                    AccessibleTexts.enable(false)
                }

                AccessibleTexts.enable(true)
                await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    let nodes = accessibleLayoutNodes(in: window)
                    let hasAllSidebar = sectionTitles.allSatisfy { title in
                        nodes.contains { $0.role == "AXButton" && $0.frame.maxX <= sidebarWidth + 1 && $0.matchesText(title) }
                    }
                    let detail = nodes.filter { $0.frame.minX >= sidebarWidth - 1 }
                    let hasSubtitle = detail.contains { $0.matchesText(aiSubtitle) }
                    let hasActiveHeader = detail.contains { $0.matchesText(activeHeader) }
                    let hasOtherHeader = detail.contains { $0.matchesText(otherHeader) }
                    let hasFooter = detail.contains { $0.matchesText(claudeFooter) }
                    let hasClaude = detail.contains { $0.role == "AXButton" && $0.label == claudeRowLabel }
                    let hasCodex = detail.contains { $0.role == "AXButton" && $0.label == codexRowLabel }
                    let hasHideCodex = detail.contains { $0.role == "AXButton" && $0.matchesText(hideCodexLabel) }
                    return hasAllSidebar && hasSubtitle && hasActiveHeader && hasOtherHeader
                        && hasFooter && hasClaude && hasCodex && hasHideCodex
                }
                host.layoutSubtreeIfNeeded()
                let contentView = try XCTUnwrap(window.contentView)
                let contentBounds = contentView.convert(contentView.bounds, to: nil).insetBy(dx: -1, dy: -1)
                let topNodes = accessibleLayoutNodes(in: window)

                // 1. Sidebar: eight evenly spaced rows of comfortable click height, plus a separated footer.
                let sidebarButtons = topNodes.filter { $0.role == "AXButton" && $0.frame.maxX <= sidebarWidth + 1 }
                let rowNodes = try sectionTitles.map { title -> AccessibleLayoutNode in
                    try XCTUnwrap(sidebarButtons.first(where: { $0.matchesText(title) }),
                                  "Missing sidebar row '\(title)' (\(place))")
                }
                XCTAssertEqual(rowNodes.count, 8, place)
                let rowHeights = rowNodes.map(\.frame.height)
                let minRowHeight = try XCTUnwrap(rowHeights.min())
                let maxRowHeight = try XCTUnwrap(rowHeights.max())
                XCTAssertGreaterThanOrEqual(minRowHeight, 28, "Sidebar rows should keep comfortable click height (\(place))")
                XCTAssertLessThanOrEqual(maxRowHeight, 42, "Unexpected sidebar row height (\(place))")
                XCTAssertLessThanOrEqual(maxRowHeight - minRowHeight, 1.5, "Sidebar rows must share height (\(place)): \(rowHeights)")
                for row in rowNodes {
                    XCTAssertTrue(contentBounds.contains(row.frame), "Sidebar row clipped (\(place)): \(row)")
                }

                let rowGaps = zip(rowNodes, rowNodes.dropFirst()).map { upper, lower in
                    upper.frame.minY - lower.frame.maxY
                }
                let minGap = try XCTUnwrap(rowGaps.min())
                let maxGap = try XCTUnwrap(rowGaps.max())
                XCTAssertGreaterThanOrEqual(minGap, 0, "Sidebar rows overlap (\(place)): \(rowGaps)")
                XCTAssertLessThanOrEqual(maxGap, 6, "Sidebar gap too large (\(place)): \(rowGaps)")
                XCTAssertLessThanOrEqual(maxGap - minGap, 1.5, "Sidebar row rhythm must be equal without 14pt spacers (\(place)): \(rowGaps)")

                let licensesNode = try XCTUnwrap(sidebarButtons.first(where: { $0.matchesText(licensesLabel) }),
                                                 "Missing '\(licensesLabel)' (\(place))")
                let doneNode = try XCTUnwrap(sidebarButtons.first(where: { $0.matchesText(doneLabel) }),
                                             "Missing '\(doneLabel)' (\(place))")
                XCTAssertTrue(contentBounds.contains(licensesNode.frame), "Licenses clipped (\(place))")
                XCTAssertTrue(contentBounds.contains(doneNode.frame), "Done clipped (\(place))")
                XCTAssertGreaterThanOrEqual(
                    rowNodes.last!.frame.minY - licensesNode.frame.maxY, 12,
                    "Sidebar footer must remain separated from menu rows (\(place))"
                )

                // 2. Detail pane: tab subtitle, section headers, privacy footer, and aligned Claude/Codex cards.
                let detailNodes = topNodes.filter { $0.frame.minX >= sidebarWidth - 1 }
                let subtitleNode = try XCTUnwrap(detailNodes.first(where: { $0.matchesText(aiSubtitle) }),
                                                 "Missing AI subtitle (\(place))")
                let activeHeaderNode = try XCTUnwrap(detailNodes.first(where: { $0.matchesText(activeHeader) }),
                                                     "Missing active header (\(place))")
                let otherHeaderNode = try XCTUnwrap(detailNodes.first(where: { $0.matchesText(otherHeader) }),
                                                    "Missing other-connections header (\(place))")
                let footerNode = try XCTUnwrap(detailNodes.first(where: { $0.matchesText(claudeFooter) }),
                                               "Missing Claude privacy footer (\(place))")
                let claudeRowNode = try XCTUnwrap(detailNodes.first(where: { $0.role == "AXButton" && $0.label == claudeRowLabel }),
                                                  "Missing active Claude row (\(place))")
                let codexRowNode = try XCTUnwrap(detailNodes.first(where: { $0.role == "AXButton" && $0.label == codexRowLabel }),
                                                 "Missing Codex row (\(place))")
                let hideCodexNode = try XCTUnwrap(detailNodes.first(where: { $0.role == "AXButton" && $0.matchesText(hideCodexLabel) }),
                                                  "Missing Codex hide button (\(place))")

                XCTAssertTrue(contentBounds.contains(subtitleNode.frame), "AI subtitle clipped (\(place))")
                XCTAssertTrue(contentBounds.contains(activeHeaderNode.frame), "Active header clipped (\(place))")
                XCTAssertTrue(contentBounds.contains(claudeRowNode.frame), "Active Claude row clipped (\(place))")
                XCTAssertEqual(claudeRowNode.help, configureTitle, "Active row missing Configure action (\(place))")
                XCTAssertEqual(claudeRowNode.value, claudeStatus.detailText, place)
                XCTAssertEqual(codexRowNode.help, configureTitle, "Codex row missing Configure action (\(place))")
                XCTAssertEqual(codexRowNode.value, codexStatus.detailText, place)

                // Descriptions and cards must wrap cleanly within the window width without overflowing right edge.
                XCTAssertLessThanOrEqual(subtitleNode.frame.maxX, size.width + 1, "Subtitle overflows (\(place))")
                XCTAssertLessThanOrEqual(footerNode.frame.maxX, size.width + 1, "Privacy footer overflows (\(place))")
                XCTAssertGreaterThanOrEqual(footerNode.frame.height, 14, "Privacy footer collapsed (\(place))")
                XCTAssertLessThanOrEqual(claudeRowNode.frame.maxX, size.width + 1, "Claude card overflows (\(place))")
                let codexTrailingEdge = max(codexRowNode.frame.maxX, hideCodexNode.frame.maxX)
                XCTAssertLessThanOrEqual(codexTrailingEdge, size.width + 1, "Codex card overflows (\(place))")

                // Consistent spacing below the tab description and between the privacy note and "Other connections".
                let subtitleToHeaderGap = subtitleNode.frame.minY - activeHeaderNode.frame.maxY
                XCTAssertGreaterThanOrEqual(subtitleToHeaderGap, 6, "First section crowds tab subtitle (\(place)): \(subtitleToHeaderGap)")
                XCTAssertLessThanOrEqual(subtitleToHeaderGap, 36, "Excessive gap under tab subtitle (\(place)): \(subtitleToHeaderGap)")

                let footerToOtherHeaderGap = footerNode.frame.minY - otherHeaderNode.frame.maxY
                XCTAssertGreaterThanOrEqual(footerToOtherHeaderGap, 10, "Privacy note crowds Other connections (\(place)): \(footerToOtherHeaderGap)")
                XCTAssertLessThanOrEqual(footerToOtherHeaderGap, 44, "Excessive gap after privacy note (\(place)): \(footerToOtherHeaderGap)")

                // Consistent horizontal alignment across section headers, footer, and active/other provider cards.
                XCTAssertLessThanOrEqual(abs(activeHeaderNode.frame.minX - otherHeaderNode.frame.minX), 2,
                                         "Section headers misaligned (\(place))")
                XCTAssertLessThanOrEqual(abs(activeHeaderNode.frame.minX - footerNode.frame.minX), 2,
                                         "Privacy footer misaligned with headers (\(place))")
                // AX reports the buttons inside each card. Only the Codex card has a separate Hide button.
                try exportPreview(of: window, size: size, named: "\(previewStem)-top.png", to: previewFolder)
                do {
                    let png = try XCTUnwrap(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
                    contentView.cacheDisplay(in: contentView.bounds, to: png)
                    let scale = CGFloat(png.pixelsWide) / size.width
                    // Sample the straight edges below each section heading, above the fold even at 640×500.
                    func border(_ header: AccessibleLayoutNode, from x: CGFloat, step: Int) throws -> CGFloat {
                        let y = Int((size.height - header.frame.minY + 38) * scale)
                        let start = Int(x * scale)
                        guard (0..<png.pixelsHigh).contains(y), start >= 0, start < png.pixelsWide else {
                            XCTFail("Measurement outside card preview for \(place)")
                            return .nan
                        }
                        let background = try XCTUnwrap(png.colorAt(x: start, y: y))
                        let edge = try XCTUnwrap((1...Int(16 * scale)).first { offset in
                            png.colorAt(x: start + offset * step, y: y) != background
                        }, "No provider border near \(x) in \(place)")
                        return CGFloat(start + edge * step) / scale
                    }
                    for (x, step) in [(activeHeaderNode.frame.minX - 5, 1), (size.width - 25, -1)] {
                        let selectedEdge = try border(activeHeaderNode, from: x, step: step)
                        let otherEdge = try border(otherHeaderNode, from: x, step: step)
                        XCTAssertEqual(selectedEdge, otherEdge, accuracy: 2, "Provider borders misaligned (\(place))")
                    }
                }

                // 3. Scrolling: verify the Form scrolls cleanly and brings Codex and Custom Instructions into view.
                let scrollView = try XCTUnwrap(detailFormScrollView(in: window, sidebarWidth: sidebarWidth),
                                               "Missing AI Form scroll view (\(place))")
                let scrollFrame = scrollView.convert(scrollView.bounds, to: nil).insetBy(dx: -1, dy: -1)
                let docView = try XCTUnwrap(scrollView.documentView, "Missing Form documentView (\(place))")
                let maxScrollY = max(0, docView.bounds.height - scrollView.contentView.bounds.height)
                if compact {
                    XCTAssertGreaterThan(maxScrollY, 0, "Compact 640x500 AI hub should be scrollable (\(place))")
                }

                let initialOriginY = scrollView.contentView.bounds.origin.y
                if maxScrollY > 0 {
                    let bottomY: CGFloat = docView.isFlipped ? maxScrollY : 0
                    docView.scroll(NSPoint(x: 0, y: bottomY))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(50))
                    XCTAssertNotEqual(scrollView.contentView.bounds.origin.y, initialOriginY,
                                      "Scrolling AI hub did not move viewport (\(place))")
                }

                let scrolledDetailNodes = accessibleLayoutNodes(in: window).filter { $0.frame.minX >= sidebarWidth - 1 }
                let scrolledInstructions = try XCTUnwrap(scrolledDetailNodes.first(where: { $0.matchesText(instructionsHeader) }),
                                                         "Missing Custom instructions header after scroll (\(place))")
                XCTAssertTrue(scrollFrame.contains(scrolledInstructions.frame),
                              "Custom instructions header outside viewport after scroll (\(place))")
                XCTAssertLessThanOrEqual(abs(activeHeaderNode.frame.minX - scrolledInstructions.frame.minX), 2,
                                         "Custom instructions header misaligned (\(place))")
                try exportPreview(of: window, size: size, named: "\(previewStem)-scrolled.png", to: previewFolder)

                // Ensure the Codex row (with Configure and Hide) fits cleanly inside the viewport either at top,
                // at the bottom, or at a mid-scroll offset.
                let codexVisibleAtTop = scrollFrame.contains(codexRowNode.frame) && scrollFrame.contains(hideCodexNode.frame)
                let codexAtBottom = scrolledDetailNodes.first(where: { $0.role == "AXButton" && $0.label == codexRowLabel })
                let hideAtBottom = scrolledDetailNodes.first(where: { $0.role == "AXButton" && $0.matchesText(hideCodexLabel) })
                let codexVisibleAtBottom = codexAtBottom.map { scrollFrame.contains($0.frame) } == true
                    && hideAtBottom.map { scrollFrame.contains($0.frame) } == true
                if !codexVisibleAtTop && !codexVisibleAtBottom && maxScrollY > 0 {
                    let midY = maxScrollY / 2
                    docView.scroll(NSPoint(x: 0, y: midY))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(50))
                    let midNodes = accessibleLayoutNodes(in: window).filter { $0.frame.minX >= sidebarWidth - 1 }
                    let midCodex = try XCTUnwrap(midNodes.first(where: { $0.role == "AXButton" && $0.label == codexRowLabel }))
                    let midHide = try XCTUnwrap(midNodes.first(where: { $0.role == "AXButton" && $0.matchesText(hideCodexLabel) }))
                    XCTAssertTrue(scrollFrame.contains(midCodex.frame), "Codex row outside viewport after mid-scroll (\(place))")
                    XCTAssertTrue(scrollFrame.contains(midHide.frame), "Codex hide button outside viewport after mid-scroll (\(place))")
                    XCTAssertEqual(midCodex.help, configureTitle, place)
                } else {
                    XCTAssertTrue(codexVisibleAtTop || codexVisibleAtBottom,
                                  "Codex row with Configure must fit in viewport (\(place))")
                }
            }

            XCTAssertEqual(testCount.withLock { $0 }, 0, "Must never run connection tests (\(langCode))")
            XCTAssertEqual(listCount.withLock { $0 }, 0, "Must never fetch model lists (\(langCode))")
            XCTAssertEqual(claudeCheckCount.withLock { $0 }, 0, "Must never probe real Claude CLI (\(langCode))")
        }
    }

    func testCommandPanelAddProviderTargetsCatalogInClassicAndHybridBars() {
        for hybrid in [false, true] {
            let defaults = makeDefaults(label: "bar-add-provider-\(hybrid)")
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.hybridBar = hybrid
            settings.activateAI(model: "sonnet")
            let keys = makeIsolatedKeyStore(settings: settings)
            let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
            let delegate = SpyCatalogPanelDelegate(settings: settings)
            panel.delegate = delegate
            defer { panel.hide() }

            panel.model.onOpenAISetupTarget(.catalog)
            XCTAssertEqual(delegate.requestedTargets, [.catalog])
        }
    }

    // MARK: - Subscription stability

    private func hopMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// Hops the main queue until one hop changes neither `revision` nor the draft instance. Every center sink
    /// bumps `revision`, so a quiet hop means nothing ran and nothing new was scheduled. A center whose events
    /// keep re-triggering themselves never goes quiet and fails here instead of hanging.
    private func settleMainQueue(
        _ center: AIProviderCenterState,
        maxHops: Int = 50,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<maxHops {
            let revision = center.revision
            let draft = ObjectIdentifier(center.draftSettings)
            await hopMainQueue()
            if center.revision == revision && ObjectIdentifier(center.draftSettings) == draft { return }
        }
        XCTFail("AIProviderCenterState never settled: main-queue events keep re-triggering themselves", file: file, line: line)
    }

    func testCleanDraftKeepsIdentityAfterMainQueueDrainsWithoutScanning() async {
        let defaults = makeDefaults(label: "stable-draft-identity")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)

        let testCount = OSAllocatedUnfairLock(initialState: 0)
        let listCount = OSAllocatedUnfairLock(initialState: 0)
        let claudeCheckCount = OSAllocatedUnfairLock(initialState: 0)
        let claude = UIClaudeStatusModel {
            claudeCheckCount.withLock { $0 += 1 }
            return ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true)
        }
        let providerState = UIProviderSetupState(
            testConnection: { _ in
                testCount.withLock { $0 += 1 }
                return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
            },
            listProviderModels: { _, _ in
                listCount.withLock { $0 += 1 }
                return ["m1"]
            }
        )
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            providerState: providerState,
            codexStatusProvider: { nil }
        )
        let initialDraft = center.draftSettings

        // Initial `@Published` replays are not live changes: the clean hub draft is not rebuilt.
        await settleMainQueue(center)
        XCTAssertTrue(center.draftSettings === initialDraft)

        // Same after inspecting a provider (which rebuilds the draft once, synchronously).
        center.inspectProvider("openai")
        let inspectedDraft = center.draftSettings
        await settleMainQueue(center)
        XCTAssertTrue(center.draftSettings === inspectedDraft)
        XCTAssertEqual(center.inspectedProviderID, "openai")
        XCTAssertFalse(center.hasUnsavedChanges)

        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(testCount.withLock { $0 }, 0)
        XCTAssertEqual(listCount.withLock { $0 }, 0)
        XCTAssertEqual(claudeCheckCount.withLock { $0 }, 0)
    }

    func testCleanDraftFollowsRealLiveChangeAndReboundDraftStillDrivesInspection() async {
        let defaults = makeDefaults(label: "live-change-refresh")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.claudePath = "/usr/local/bin/claude"
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let claude = UIClaudeStatusModel {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true)
        }
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            codexStatusProvider: { nil }
        )
        await settleMainQueue(center)

        // Hub (nothing inspected): a real live switch refreshes the clean draft once, then goes quiet.
        let hubDraft = center.draftSettings
        settings.activateAI(model: "openai/gpt-5.4-mini")
        await settleMainQueue(center)
        XCTAssertFalse(center.draftSettings === hubDraft)
        XCTAssertEqual(center.draftSettings.model, settings.model)
        XCTAssertNil(center.inspectedProviderID)

        // Inspecting another provider: a live change outside it refreshes the clean draft and keeps the target.
        center.inspectProvider("ollama")
        await settleMainQueue(center)
        let staleDraft = center.draftSettings
        settings.claudePath = "/opt/homebrew/bin/claude"
        await settleMainQueue(center)
        let reboundDraft = center.draftSettings
        XCTAssertFalse(reboundDraft === staleDraft)
        XCTAssertEqual(reboundDraft.claudePath, "/opt/homebrew/bin/claude")
        XCTAssertEqual(center.inspectedProviderID, "ollama")
        XCTAssertEqual(reboundDraft.providerID, "ollama")

        // The replaced draft is no longer observed...
        staleDraft.model = "custom-openai/qwen3-32b"
        await settleMainQueue(center)
        XCTAssertEqual(center.inspectedProviderID, "ollama")

        // ...while a provider switch made on the rebuilt draft still moves the inspected provider.
        reboundDraft.model = "custom-openai/qwen3-32b"
        await settleMainQueue(center)
        XCTAssertTrue(center.draftSettings === reboundDraft)
        XCTAssertEqual(center.inspectedProviderID, "custom-openai")

        XCTAssertEqual(settings.model, "openai/gpt-5.4-mini")
    }

    func testDirtyDraftSurvivesLiveChangeWithoutRebuild() async {
        let defaults = makeDefaults(label: "dirty-draft-protected")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.claudePath = "/usr/local/bin/claude"
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let claude = UIClaudeStatusModel {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true)
        }
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            codexStatusProvider: { nil }
        )

        center.inspectProvider("custom-openai")
        center.providerState.baseURLDraft = "https://llm.example.com/v1"
        center.providerState.keyDraft = "sk-synthetic-draft"
        center.draftSettings.setImageMode(.never, for: .customOpenAI)
        await settleMainQueue(center)
        XCTAssertTrue(center.hasUnsavedChanges)
        let dirtyDraft = center.draftSettings

        // Live changes while the draft is dirty must neither rebuild nor reset it.
        settings.claudePath = "/opt/homebrew/bin/claude"
        await settleMainQueue(center)

        XCTAssertTrue(center.draftSettings === dirtyDraft)
        XCTAssertTrue(center.hasUnsavedChanges)
        XCTAssertEqual(center.inspectedProviderID, "custom-openai")
        XCTAssertEqual(center.draftSettings.imageMode(for: .customOpenAI), .never)
        XCTAssertEqual(center.providerState.baseURLDraft, "https://llm.example.com/v1")
        XCTAssertEqual(center.providerState.keyDraft, "sk-synthetic-draft")
        XCTAssertNil(settings.providerBaseURLs["custom-openai"])
        XCTAssertNotEqual(settings.imageMode(for: .customOpenAI), .never)
        XCTAssertEqual(settings.model, "sonnet")
    }

    // MARK: - Changes saved elsewhere (setup, the bar) while a provider is inspected

    private let serverA = "http://localhost:8000/v1"
    private let serverB = "http://192.168.1.20:8000/v1"

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        try? await eventually(condition)
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// A center over `settings` whose model list and connection test answer at once, without any server.
    private func makeAnsweringCenter(settings: AppSettings, keys: APIKeyStore) -> AIProviderCenterState {
        AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: UIClaudeStatusModel { ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true) },
            providerState: UIProviderSetupState(
                testConnection: { _ in ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok") },
                listProviderModels: { _, _ in ["m", "m2"] }
            ),
            codexStatusProvider: { nil }
        )
    }

    /// Lists and tests the inspected draft, as "Refresh models" and "Test connection" do.
    private func listAndTest(_ center: AIProviderCenterState, keys: APIKeyStore) async {
        let state = center.providerState
        state.refreshDraftModels(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        state.testDraft(for: .customOpenAI, settings: center.draftSettings, keys: keys)
        await waitUntil { !state.fetchedModels.isEmpty && state.testResult != nil }
    }

    func testCleanDraftTakesAnAddressSavedElsewhereWithoutAPromptAndOnlyThenDropsTheListAndTest() async throws {
        let settings = AppSettings(defaults: makeDefaults(label: "clean-follows-address"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        settings.setBaseURL(serverA, for: .customOpenAI)
        settings.setRememberedModel("m", for: "custom-openai")
        let keys = makeIsolatedKeyStore(settings: settings)
        let center = makeAnsweringCenter(settings: settings, keys: keys)
        center.inspectProvider("custom-openai")
        await settleMainQueue(center)
        await listAndTest(center, keys: keys)

        // A change outside the inspected provider keeps its list and test.
        settings.claudePath = "/opt/homebrew/bin/claude"
        await settleMainQueue(center)
        XCTAssertEqual(center.providerState.fetchedModels, ["m", "m2"])
        XCTAssertNotNil(center.providerState.testResult)

        // Setup saves the same provider with address B. Not an edit here, even before the change reaches the queue.
        settings.setBaseURL(serverB, for: .customOpenAI)
        XCTAssertFalse(center.hasUnsavedChanges)
        await settleMainQueue(center)

        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertFalse(center.hasConflictingSavedChange)
        XCTAssertEqual(center.providerState.baseURLDraft, serverB)
        XCTAssertEqual(center.draftSettings.providerBaseURLs["custom-openai"], serverB)
        XCTAssertTrue(center.providerState.fetchedModels.isEmpty, "Another server: the list was A's")
        XCTAssertNil(center.providerState.testResult)
        XCTAssertEqual(center.inspectedProviderID, "custom-openai")
        // Following writes nothing and activates nothing.
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.providerID, AppSettings.claudeProviderID)
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.providerBaseURLs["custom-openai"], serverB)
        let snapshot = try XCTUnwrap(ProviderConfigSnapshot(settings, providerID: "custom-openai"))
        XCTAssertEqual(snapshot.baseURL, serverB)
        XCTAssertFalse(snapshot.description.contains("192.168"))

        XCTAssertTrue(center.requestWindowClose(onClose: {}))
        XCTAssertNil(center.pendingDiscardAction)
    }

    func testCleanDraftTakesAModelPickedOnTheBarKeepsTheListAndRefusesAStaleUseBeforeTheEventArrives() async {
        let settings = AppSettings(defaults: makeDefaults(label: "clean-follows-model"), preferredLanguages: ["en-US"])
        settings.setBaseURL(serverA, for: .customOpenAI)
        settings.activateAI(model: "custom-openai/m")
        let keys = makeIsolatedKeyStore(settings: settings)
        let center = makeAnsweringCenter(settings: settings, keys: keys)
        center.inspectProvider("custom-openai")
        await settleMainQueue(center)
        await listAndTest(center, keys: keys)

        // The bar picks m2 of the same provider. Before that reaches the queue, "Save and use" of the clean draft
        // that still shows m must not bring m back: it stops, and the draft takes m2 at once.
        settings.activateAI(model: "custom-openai/m2")
        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertTrue(center.hasConflictingSavedChange)
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        XCTAssertEqual(settings.model, "custom-openai/m2")
        XCTAssertEqual(center.inspectedDraftModelName, "m2")

        await settleMainQueue(center)
        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertFalse(center.hasConflictingSavedChange)
        XCTAssertEqual(center.inspectedDraftModelName, "m2")
        XCTAssertEqual(center.providerState.baseURLDraft, serverA)
        XCTAssertEqual(center.providerState.fetchedModels, ["m", "m2"], "Another model alone keeps the list")
        XCTAssertNil(center.providerState.testResult, "The test was about m")
        XCTAssertNil(center.pendingDiscardAction)

        // The provider is active: Save alone is refused and writes nothing; "Save and use" of the followed draft
        // saves it, and m2 stays.
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        XCTAssertEqual(settings.model, "custom-openai/m2")
        XCTAssertTrue(center.canCommitInspectedProvider)
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertNil(center.saveError)
        XCTAssertEqual(settings.model, "custom-openai/m2")
        XCTAssertEqual(settings.providerBaseURLs["custom-openai"], serverA)
    }

    func testDirtyDraftKeepsItsEditsAndRefusesToSaveOverAChangeMadeElsewhereBeforeAndAfterTheEvent() async throws {
        let settings = AppSettings(defaults: makeDefaults(label: "dirty-conflict"), preferredLanguages: ["en-US"])
        settings.setBaseURL(serverA, for: .customOpenAI)
        settings.activateAI(model: "custom-openai/m")
        let keys = makeIsolatedKeyStore(settings: settings)
        let center = makeAnsweringCenter(settings: settings, keys: keys)
        center.inspectProvider("custom-openai")
        center.draftSettings.model = "custom-openai/m3"
        center.draftSettings.setImageMode(.never, for: .customOpenAI)
        center.providerState.keyDraft = "sk-synthetic-draft"
        XCTAssertTrue(center.hasUnsavedChanges)
        let addressA = try XCTUnwrap(URL(string: serverA))
        let addressB = try XCTUnwrap(URL(string: serverB))

        // Another window saves address B and the bar picks m2, all on the same provider.
        settings.setBaseURL(serverB, for: .customOpenAI)
        settings.activateAI(model: "custom-openai/m2")

        func assertRefusedAndKept(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(center.hasUnsavedChanges, file: file, line: line)
            XCTAssertTrue(center.hasConflictingSavedChange, file: file, line: line)
            XCTAssertFalse(center.saveConfiguration(), file: file, line: line)
            XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"), file: file, line: line)
            XCTAssertFalse(center.saveAndActivate(), file: file, line: line)
            XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"), file: file, line: line)
            // Nothing older replaced what was saved elsewhere: model, address, image input, key.
            XCTAssertEqual(settings.model, "custom-openai/m2", file: file, line: line)
            XCTAssertEqual(settings.providerBaseURLs["custom-openai"], serverB, file: file, line: line)
            XCTAssertEqual(settings.imageMode(for: .customOpenAI), .automatic, file: file, line: line)
            XCTAssertEqual(keys.status(for: "custom-openai", address: addressA), .absent, file: file, line: line)
            XCTAssertEqual(keys.status(for: "custom-openai", address: addressB), .absent, file: file, line: line)
            // The draft keeps every edit.
            XCTAssertEqual(center.inspectedDraftModelName, "m3", file: file, line: line)
            XCTAssertEqual(center.draftSettings.imageMode(for: .customOpenAI), .never, file: file, line: line)
            XCTAssertEqual(center.providerState.baseURLDraft, serverA, file: file, line: line)
            XCTAssertEqual(center.providerState.keyDraft, "sk-synthetic-draft", file: file, line: line)
        }
        // Checked on the spot, before the changes reach the main queue...
        assertRefusedAndKept()
        let dirtyDraft = center.draftSettings
        // ...and after: the edited draft is neither rebuilt nor reset.
        await settleMainQueue(center)
        XCTAssertTrue(center.draftSettings === dirtyDraft)
        assertRefusedAndKept()

        // Leaving asks first; once discarded, the provider shows what was saved elsewhere.
        center.requestBackToHub()
        XCTAssertEqual(center.pendingDiscardAction, .backToHub)
        center.confirmDiscard()
        center.inspectProvider("custom-openai")
        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertFalse(center.hasConflictingSavedChange)
        XCTAssertEqual(center.providerState.baseURLDraft, serverB)
        XCTAssertEqual(center.inspectedDraftModelName, "m2")
        XCTAssertEqual(center.providerState.keyDraft, "")
    }

    // MARK: - Local server detail

    func testEnteringLocalServerDetailInMountedSettingsNeitherListsTestsNorSavesModel() async throws {
        let defaults = makeDefaults(label: "local-detail-no-list")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .english
        settings.activateAI(model: "sonnet")
        // A remembered model gives the local server a complete config, so an automatic list request could run.
        settings.setRememberedModel("llama3", for: "ollama")
        let keys = makeIsolatedKeyStore(settings: settings)

        let testCount = OSAllocatedUnfairLock(initialState: 0)
        let listCount = OSAllocatedUnfairLock(initialState: 0)
        let providerState = UIProviderSetupState(
            testConnection: { _ in
                testCount.withLock { $0 += 1 }
                return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
            },
            listProviderModels: { _, _ in
                listCount.withLock { $0 += 1 }
                return ["qwen3.5", "llama3"]
            }
        )
        let claude = UIClaudeStatusModel {
            ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true)
        }
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: claude,
            providerState: providerState,
            codexStatusProvider: { nil }
        )

        let view = SettingsView(
            settings: settings,
            permissions: UIPermissionMonitor(permissions: AIProviderTestPermissions()),
            claude: claude,
            audioDevices: AudioInputDeviceCatalog(),
            shortcuts: ShortcutCenter(settings: settings, registrar: AIProviderTestRegistrar()),
            loginItem: LoginItemController(service: InertLoginItemService()),
            navigation: SettingsNavigationModel(initialSection: .ai),
            aiCenter: center
        )
        .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: SettingsWindowController.defaultContentSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.close()
            AccessibleTexts.enable(false)
        }
        AccessibleTexts.enable(true)
        host.layoutSubtreeIfNeeded()
        await settleMainQueue(center)

        // Enter the local server's detail while the view is mounted, so its rows actually appear.
        center.inspectProvider("ollama")
        let enteredDraft = center.draftSettings
        let enteredModel = enteredDraft.model
        host.layoutSubtreeIfNeeded()
        _ = AccessibleTexts.all(in: window)
        try await Task.sleep(for: .milliseconds(200))
        await settleMainQueue(center)
        host.layoutSubtreeIfNeeded()

        // The detail is really shown: its model list row (where a list request would start) is on screen.
        try await eventually {
            host.layoutSubtreeIfNeeded()
            return AccessibleTexts.all(in: window).contains("Refresh models")
        }
        let texts = AccessibleTexts.all(in: window)
        XCTAssertTrue(texts.contains("Refresh models"), "Local server detail not mounted: \(texts)")
        XCTAssertEqual(center.inspectedProviderID, "ollama")

        // Entering alone asks the server nothing and changes nothing.
        XCTAssertEqual(listCount.withLock { $0 }, 0, "Entering a local server's detail must not list its models")
        XCTAssertEqual(testCount.withLock { $0 }, 0, "Entering a local server's detail must not test it")
        XCTAssertTrue(center.providerState.fetchedModels.isEmpty)
        XCTAssertFalse(center.providerState.refreshing)
        XCTAssertFalse(center.providerState.testing)
        XCTAssertNil(center.providerState.testResult)
        XCTAssertTrue(center.draftSettings === enteredDraft)
        XCTAssertEqual(center.draftSettings.model, enteredModel)
        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertNil(center.pendingDiscardAction)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.providerID, AppSettings.claudeProviderID)
        XCTAssertEqual(settings.lastModel(for: .ollama), "llama3")
        XCTAssertNil(settings.providerBaseURLs["ollama"])
    }

    // MARK: - Local server model list (#9)

    private typealias PendingLists = OSAllocatedUnfairLock<[(url: URL, reply: CheckedContinuation<[String], any Error>)]>

    /// A center whose model lists wait until the test answers them (in request order, with the address each asked)
    /// and whose connection test answers `testReply`, counted in `tests`.
    private func makeLocalCenter(
        settings: AppSettings, keys: APIKeyStore, lists: PendingLists,
        testReply: OSAllocatedUnfairLock<ModelConnectionTest> = OSAllocatedUnfairLock(
            initialState: ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")),
        tests: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0)
    ) -> AIProviderCenterState {
        AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: UIClaudeStatusModel { ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true) },
            providerState: UIProviderSetupState(
                testConnection: { _ in
                    tests.withLock { $0 += 1 }
                    return testReply.withLock { $0 }
                },
                listProviderModels: { config, _ in
                    try await withCheckedThrowingContinuation { reply in lists.withLock { $0.append((config.baseURL, reply)) } }
                },
                openCodeSignIn: { .absent }
            ),
            codexStatusProvider: { nil }
        )
    }

    /// "Refresh models" for the inspected local server, until request number `count` waits for its answer.
    private func requestList(_ center: AIProviderCenterState, _ preset: ModelPreset, keys: APIKeyStore,
                             lists: PendingLists, count: Int) async {
        center.providerState.refreshDraftModels(for: preset, settings: center.draftSettings, keys: keys)
        await waitUntil { lists.withLock { $0.count } == count }
    }

    /// Answers list request `index` and waits until the state took the answer.
    private func answer(_ center: AIProviderCenterState, _ lists: PendingLists, _ index: Int,
                        with result: Result<[String], any Error>) async {
        lists.withLock { $0[index] }.reply.resume(with: result)
        await waitUntil { !center.providerState.refreshing }
    }

    /// The shared editor over the center's draft, as Settings shows it: what its model picker offers.
    private func editor(_ center: AIProviderCenterState, _ preset: ModelPreset, keys: APIKeyStore) -> UIProviderSetup {
        UIProviderSetup(preset: preset, settings: center.draftSettings, keys: keys, state: center.providerState)
    }

    /// The editor's "Test connection" while the current list doesn't allow the local model: it says why, and a direct
    /// `runTest()` neither starts a test nor reaches the server.
    private func assertTestBlocked(_ center: AIProviderCenterState, _ preset: ModelPreset, keys: APIKeyStore,
                                   tests: OSAllocatedUnfairLock<Int>, file: StaticString = #filePath, line: UInt = #line) {
        let setup = editor(center, preset, keys: keys)
        let before = tests.withLock { $0 }
        XCTAssertNotNil(setup.testBlocker, file: file, line: line)
        setup.runTest()
        XCTAssertFalse(center.providerState.testing, file: file, line: line)
        XCTAssertEqual(tests.withLock { $0 }, before, file: file, line: line)
    }

    private func availability(_ center: AIProviderCenterState, _ preset: ModelPreset) -> LocalModelAvailability {
        center.providerState.localModelAvailability(for: preset, settings: center.draftSettings)
    }

    /// Nothing in Settings uses the inspected local model now: neither the button state, nor the check, nor a direct
    /// "Use model" call, which shows `message` and writes nothing.
    private func assertUseRefused(_ center: AIProviderCenterState, _ settings: AppSettings, message: String,
                                  model: String = "sonnet", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(center.canActivateInspectedProvider, file: file, line: line)
        XCTAssertEqual(center.draftCommitIssue(activating: true), .notReady(message), file: file, line: line)
        XCTAssertFalse(center.saveAndActivate(), file: file, line: line)
        XCTAssertEqual(center.saveError, message, file: file, line: line)
        XCTAssertEqual(settings.model, model, file: file, line: line)
    }

    func testOllamaListMatchesAMissingTagAsLatestAfterTheLastSlashAndLMStudioOnlyTheExactID() {
        let listed = ["llama3:latest", "Registry.Local:5000/team/Qwen3.5", "hf.co/user/repo:Q4_K_M"]
        XCTAssertEqual(ModelPreset.ollama.listedModel(matching: "llama3", in: listed), "llama3:latest")
        XCTAssertEqual(ModelPreset.ollama.listedModel(matching: " LLAMA3:latest ", in: listed), "llama3:latest")
        XCTAssertNil(ModelPreset.ollama.listedModel(matching: "llama3:8b", in: listed))
        // A registry's port is no tag: the listed name, spelled as the server spells it, is what is matched.
        XCTAssertEqual(ModelPreset.ollama.listedModel(matching: "registry.local:5000/team/qwen3.5:latest", in: listed),
                       "Registry.Local:5000/team/Qwen3.5")
        XCTAssertNil(ModelPreset.ollama.listedModel(matching: "registry.local:5000/team/qwen3.5:7b", in: listed))
        XCTAssertEqual(ModelPreset.ollama.listedModel(matching: "hf.co/user/repo:Q4_K_M", in: listed), "hf.co/user/repo:Q4_K_M")
        XCTAssertNil(ModelPreset.ollama.listedModel(matching: "hf.co/user/repo", in: listed))
        XCTAssertNil(ModelPreset.ollama.listedModel(matching: "  ", in: listed))
        XCTAssertEqual(ModelPreset.lmstudio.listedModel(matching: "qwen3.5-7b", in: ["qwen3.5-7b"]), "qwen3.5-7b")
        XCTAssertNil(ModelPreset.lmstudio.listedModel(matching: "Qwen3.5-7B", in: ["qwen3.5-7b"]))
        XCTAssertNil(ModelPreset.lmstudio.listedModel(matching: "qwen3.5-7b:latest", in: ["qwen3.5-7b"]))
    }

    func testOllamaModelIsUsedOnlyFromItsCurrentListThroughFailureRetryCancelAndAnotherModel() async {
        let settings = AppSettings(defaults: makeDefaults(label: "local-ollama-list"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let lists = PendingLists(initialState: [])
        let tests = OSAllocatedUnfairLock(initialState: 0)
        let center = makeLocalCenter(settings: settings, keys: keys, lists: lists, tests: tests)
        let state = center.providerState
        let title = ModelPreset.ollama.localizedTitle
        let defaultModel = ModelPreset.ollama.defaultModel
        center.inspectProvider("ollama")

        // Entering asks nothing; the preset's default can't be used unchecked.
        XCTAssertEqual(center.inspectedDraftModelName, defaultModel)
        XCTAssertEqual(availability(center, .ollama), .notChecked)
        assertUseRefused(center, settings, message: L10n.format("provider.local.not_checked", title))
        XCTAssertEqual(lists.withLock { $0.count }, 0)

        // Loading, then the server isn't there: its own message, no id typed by hand instead.
        await requestList(center, .ollama, keys: keys, lists: lists, count: 1)
        XCTAssertEqual(availability(center, .ollama), .loading)
        assertUseRefused(center, settings, message: L10n.format("provider.local.loading", title))
        await answer(center, lists, 0, with: .failure(ModelListingError(message: "Ollama isn't running", reason: .other)))
        XCTAssertEqual(availability(center, .ollama), .serverUnavailable("Ollama isn't running"))
        assertUseRefused(center, settings, message: "Ollama isn't running")
        XCTAssertFalse(state.offersManualModelID)
        XCTAssertEqual(editor(center, .ollama, keys: keys).modelOptions, [])

        // Try again: the server answers, but the default model isn't pulled, and an id typed by hand isn't listed
        // either, also when a listed one was chosen before it.
        await requestList(center, .ollama, keys: keys, lists: lists, count: 2)
        await answer(center, lists, 1, with: .success(["llama3:latest", "qwen3.5"]))
        XCTAssertEqual(availability(center, .ollama), .modelMissing(defaultModel))
        assertUseRefused(center, settings, message: L10n.format("provider.local.model_missing.ollama", defaultModel))
        // The picker offers the list only, not the default that isn't on it, and nothing tests it.
        XCTAssertEqual(editor(center, .ollama, keys: keys).modelOptions, ["llama3:latest", "qwen3.5"])
        assertTestBlocked(center, .ollama, keys: keys, tests: tests)
        center.draftSettings.model = "ollama/qwen3.5"
        state.customModel = "mistral"
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.format("provider.local.model_missing.ollama", "mistral"))
        XCTAssertEqual(settings.model, "sonnet")

        // Models from the same list, one after another: no new request, the list and the user's id stay.
        center.draftSettings.model = "ollama/qwen3.5"
        XCTAssertEqual(availability(center, .ollama), .listed("qwen3.5"))
        center.draftSettings.model = "ollama/llama3"
        XCTAssertEqual(availability(center, .ollama), .listed("llama3:latest"))
        XCTAssertTrue(center.canActivateInspectedProvider)
        XCTAssertNil(center.draftCommitIssue(activating: true))
        XCTAssertEqual(state.fetchedModels, ["llama3:latest", "qwen3.5"])
        XCTAssertEqual(lists.withLock { $0.count }, 2)

        // A refresh that runs or is cancelled leaves no list to use; the cancelled one's late answer is dropped.
        await requestList(center, .ollama, keys: keys, lists: lists, count: 3)
        assertUseRefused(center, settings, message: L10n.format("provider.local.loading", title))
        assertTestBlocked(center, .ollama, keys: keys, tests: tests)
        XCTAssertTrue(state.refreshing, "Test connection left the refresh running")
        state.cancelModelRefresh()
        XCTAssertEqual(availability(center, .ollama), .notChecked)
        assertUseRefused(center, settings, message: L10n.format("provider.local.not_checked", title))
        XCTAssertEqual(editor(center, .ollama, keys: keys).modelOptions, [], "No out-of-date options after a cancel")
        assertTestBlocked(center, .ollama, keys: keys, tests: tests)
        lists.withLock { $0[2] }.reply.resume(returning: ["llama3"])
        await settleMainQueue(center)
        XCTAssertEqual(state.fetchedModels, ["llama3:latest", "qwen3.5"])
        XCTAssertEqual(availability(center, .ollama), .notChecked)

        // A current list again, then a test that got text back confirms it; using it keeps the id as chosen.
        await requestList(center, .ollama, keys: keys, lists: lists, count: 4)
        await answer(center, lists, 3, with: .success(["llama3:latest", "llama3"]))
        XCTAssertEqual(availability(center, .ollama), .listed("llama3:latest"))
        XCTAssertEqual(editor(center, .ollama, keys: keys).modelOptions, ["llama3:latest"], "llama3 is llama3:latest")
        XCTAssertEqual(tests.withLock { $0 }, 0, "Choosing a listed model needs no test")
        // Chosen from the list, "Test connection" may run (only on request).
        XCTAssertNil(editor(center, .ollama, keys: keys).testBlocker)
        editor(center, .ollama, keys: keys).runTest()
        XCTAssertTrue(state.testing)
        await waitUntil { state.testResult != nil }
        XCTAssertEqual(tests.withLock { $0 }, 1)
        XCTAssertEqual(availability(center, .ollama), .confirmed("llama3:latest"))
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.model, "ollama/llama3")
        XCTAssertEqual(lists.withLock { $0.map(\.url) }, Array(repeating: ModelPreset.ollama.baseURL, count: 4))
    }

    func testLocalListOfAnotherAddressNeverCountsAfterAToBToAOrForATypedAddressAndANewServerCanBeRefreshed() async {
        let settings = AppSettings(defaults: makeDefaults(label: "local-a-b-a"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let lists = PendingLists(initialState: [])
        let tests = OSAllocatedUnfairLock(initialState: 0)
        let center = makeLocalCenter(settings: settings, keys: keys, lists: lists, tests: tests)
        let state = center.providerState
        let title = ModelPreset.ollama.localizedTitle
        let notChecked = L10n.format("provider.local.not_checked", title)
        let a = "http://192.168.1.50:11434", b = "http://192.168.1.60:11434"
        func setAddress(_ address: String) {
            // As the field does: the typed text, saved into the draft at once.
            state.baseURLDraft = address
            XCTAssertTrue(center.draftSettings.setBaseURL(address, for: .ollama))
        }
        center.inspectProvider("ollama")
        center.draftSettings.model = "ollama/llama3"
        setAddress(a)

        // A's list is still on its way while the address goes to B and back to A: its late answer counts for nothing.
        await requestList(center, .ollama, keys: keys, lists: lists, count: 1)
        setAddress(b)
        setAddress(a)
        lists.withLock { $0[0] }.reply.resume(returning: ["llama3"])
        await settleMainQueue(center)
        XCTAssertTrue(state.fetchedModels.isEmpty)
        XCTAssertEqual(availability(center, .ollama), .notChecked)
        assertUseRefused(center, settings, message: notChecked)

        // A's own current list, then B typed but not saved into the draft yet: A's list doesn't count for B.
        await requestList(center, .ollama, keys: keys, lists: lists, count: 2)
        await answer(center, lists, 1, with: .success(["llama3"]))
        XCTAssertTrue(center.canActivateInspectedProvider)
        state.baseURLDraft = b
        assertUseRefused(center, settings, message: notChecked)
        state.baseURLDraft = a
        XCTAssertTrue(center.canActivateInspectedProvider)

        // B saved into the draft drops A's list. B has no model yet; the user refreshes once it has one.
        setAddress(b)
        XCTAssertTrue(state.fetchedModels.isEmpty)
        assertUseRefused(center, settings, message: notChecked)
        await requestList(center, .ollama, keys: keys, lists: lists, count: 3)
        await answer(center, lists, 2, with: .success([]))
        XCTAssertEqual(availability(center, .ollama), .emptyList)
        XCTAssertNil(state.listError, "No advice to type an id instead")
        XCTAssertEqual(editor(center, .ollama, keys: keys).modelOptions, [], "Not even the draft's own id")
        XCTAssertFalse(state.offersManualModelID)
        assertTestBlocked(center, .ollama, keys: keys, tests: tests)
        assertUseRefused(center, settings, message: L10n.tr("provider.local.empty_list.ollama"))
        await requestList(center, .ollama, keys: keys, lists: lists, count: 4)
        await answer(center, lists, 3, with: .success(["llama3"]))
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.model, "ollama/llama3")
        XCTAssertEqual(settings.providerBaseURLs["ollama"], b)
        XCTAssertEqual(lists.withLock { $0.map { $0.url.host() } }, ["192.168.1.50", "192.168.1.50", "192.168.1.60", "192.168.1.60"])
    }

    func testLMStudioListedModelNeedsNoTestOnlyATestWithTextConfirmsItAndA404NeverStandsInForTheList() async {
        let settings = AppSettings(defaults: makeDefaults(label: "local-lmstudio"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let lists = PendingLists(initialState: [])
        let reply = OSAllocatedUnfairLock(initialState: ModelConnectionTest(
            ok: false, firstTokenMs: nil, totalMs: 3, message: "No models loaded. Load a model in LM Studio."))
        let tests = OSAllocatedUnfairLock(initialState: 0)
        let center = makeLocalCenter(settings: settings, keys: keys, lists: lists, testReply: reply, tests: tests)
        let state = center.providerState
        center.inspectProvider("lmstudio")
        // LM Studio may need a key on this Mac too: the optional field is there before any key is saved.
        XCTAssertTrue(editor(center, .lmstudio, keys: keys).showsKeyField)
        func test() async {
            state.testDraft(for: .lmstudio, settings: center.draftSettings, keys: keys)
            await waitUntil { state.testResult != nil && !state.testing }
        }

        // LM Studio has no default model: the list is current, but nothing is chosen yet.
        await requestList(center, .lmstudio, keys: keys, lists: lists, count: 1)
        await answer(center, lists, 0, with: .success(["qwen3.5-7b", "gemma-4"]))
        XCTAssertEqual(availability(center, .lmstudio), .noModelSelected)
        XCTAssertEqual(editor(center, .lmstudio, keys: keys).modelOptions, ["qwen3.5-7b", "gemma-4"])
        assertUseRefused(center, settings, message: L10n.tr("provider.local.no_model"))
        assertTestBlocked(center, .lmstudio, keys: keys, tests: tests)

        // Visible on the list: usable without a test. A reply that it isn't loaded, or one without text, confirms nothing.
        center.draftSettings.model = "lmstudio/qwen3.5-7b"
        XCTAssertEqual(availability(center, .lmstudio), .listed("qwen3.5-7b"))
        XCTAssertTrue(center.canActivateInspectedProvider)
        await test()
        XCTAssertEqual(availability(center, .lmstudio), .listed("qwen3.5-7b"))
        reply.withLock { $0 = ModelConnectionTest(ok: true, firstTokenMs: nil, totalMs: 3, message: "ok") }
        await test()
        XCTAssertEqual(availability(center, .lmstudio), .listed("qwen3.5-7b"))
        reply.withLock { $0 = ModelConnectionTest(ok: true, firstTokenMs: 2, totalMs: 3, message: "ok") }
        await test()
        XCTAssertEqual(availability(center, .lmstudio), .confirmed("qwen3.5-7b"))
        // Another model of the same list: the test was about the first one.
        center.draftSettings.model = "lmstudio/gemma-4"
        XCTAssertEqual(availability(center, .lmstudio), .listed("gemma-4"))
        XCTAssertEqual(lists.withLock { $0.count }, 1)

        // A 404 for the list: no id by hand, and a test that answers afterwards doesn't stand in for the list.
        await requestList(center, .lmstudio, keys: keys, lists: lists, count: 2)
        await answer(center, lists, 1, with: .failure(ModelListingError(message: "not found", reason: .notFound)))
        XCTAssertFalse(state.offersManualModelID)
        await test()
        XCTAssertEqual(availability(center, .lmstudio), .serverUnavailable("not found"))
        assertUseRefused(center, settings, message: "not found")
        XCTAssertEqual(editor(center, .lmstudio, keys: keys).modelOptions, [], "No out-of-date options after a failure")

        // An empty answer: the LM Studio instruction, not the advice to type an id.
        await requestList(center, .lmstudio, keys: keys, lists: lists, count: 3)
        await answer(center, lists, 2, with: .success([]))
        XCTAssertNil(state.listError)
        XCTAssertEqual(editor(center, .lmstudio, keys: keys).modelOptions, [])
        assertUseRefused(center, settings, message: L10n.tr("provider.local.empty_list.lmstudio"))
        assertTestBlocked(center, .lmstudio, keys: keys, tests: tests)
    }

    func testLocalServerInUseIsNotAskedAgainButANewKeyNeedsAListAndACurrentAnswerWithoutItsModelStopsIt() async throws {
        let settings = AppSettings(defaults: makeDefaults(label: "local-in-use"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "lmstudio/qwen3.5-7b")
        let keys = makeIsolatedKeyStore(settings: settings)
        let address = settings.baseURL(for: .lmstudio)
        let lists = PendingLists(initialState: [])
        let center = makeLocalCenter(settings: settings, keys: keys, lists: lists)
        let state = center.providerState
        let title = ModelPreset.lmstudio.localizedTitle
        center.inspectProvider("lmstudio")

        // Left as it is, the server in use is usable without a request; another image setting saves without one.
        XCTAssertTrue(center.canActivateInspectedProvider)
        XCTAssertNil(center.draftCommitIssue(activating: true))
        center.draftSettings.setImageMode(.never, for: .lmstudio)
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.imageMode(for: .lmstudio), .never)
        XCTAssertEqual(lists.withLock { $0.count }, 0)

        // A new key is another connection: not before a list of this draft, and the key isn't written meanwhile.
        state.keyDraft = "sk-local"
        assertUseRefused(center, settings, message: L10n.format("provider.local.not_checked", title), model: "lmstudio/qwen3.5-7b")
        XCTAssertEqual(keys.status(for: "lmstudio", address: address), .absent)
        await requestList(center, .lmstudio, keys: keys, lists: lists, count: 1)
        await answer(center, lists, 0, with: .success(["qwen3.5-7b"]))
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(keys.status(for: "lmstudio", address: address), .present)
        XCTAssertEqual(settings.model, "lmstudio/qwen3.5-7b")

        // The server answers now without the model in use: even an unchanged connection isn't saved over that answer.
        await requestList(center, .lmstudio, keys: keys, lists: lists, count: 2)
        await answer(center, lists, 1, with: .success(["gemma-4"]))
        center.draftSettings.setImageMode(.always, for: .lmstudio)
        assertUseRefused(center, settings, message: L10n.format("provider.local.model_missing.lmstudio", "qwen3.5-7b"),
                         model: "lmstudio/qwen3.5-7b")
        XCTAssertEqual(settings.imageMode(for: .lmstudio), .never)

        // Removing the key in use stays possible without a list (#8): the model stays selected.
        center.requestBackToHub()
        center.confirmDiscard()
        center.inspectProvider("lmstudio")
        state.stageKeyRemoval()
        XCTAssertTrue(center.canCommitInspectedProvider)
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(keys.status(for: "lmstudio", address: address), .absent)
        XCTAssertEqual(settings.model, "lmstudio/qwen3.5-7b")
        XCTAssertEqual(lists.withLock { $0.count }, 2)
    }

    // MARK: - OpenCode readiness (07)

    private typealias PendingTests = OSAllocatedUnfairLock<[CheckedContinuation<ModelConnectionTest, Never>]>

    /// OpenCode's editor state with stand-ins for `opencode models` and the test, answered by the test.
    private func makeOpenCodeState(lists: PendingLists, tests: PendingTests) -> UIProviderSetupState {
        UIProviderSetupState(
            testConnection: { _ in await withCheckedContinuation { reply in tests.withLock { $0.append(reply) } } },
            listProviderModels: { config, _ in
                try await withCheckedThrowingContinuation { reply in lists.withLock { $0.append((config.baseURL, reply)) } }
            },
            openCodeSignIn: { .absent })
    }

    private func requestOpenCodeList(_ state: UIProviderSetupState, _ settings: AppSettings, keys: APIKeyStore,
                                     lists: PendingLists, count: Int) async {
        state.refreshDraftModels(for: .opencode, settings: settings, keys: keys)
        await waitUntil { lists.withLock { $0.count } == count }
    }

    private func listOpenCode(_ state: UIProviderSetupState, _ settings: AppSettings, keys: APIKeyStore,
                              lists: PendingLists, answer result: Result<[String], any Error>) async {
        let index = lists.withLock { $0.count }
        await requestOpenCodeList(state, settings, keys: keys, lists: lists, count: index + 1)
        XCTAssertEqual(state.localModelAvailability(for: .opencode, settings: settings), .loading)
        lists.withLock { $0[index] }.reply.resume(with: result)
        await waitUntil { !state.refreshing }
    }

    private func hopMainQueue(times: Int) async {
        for _ in 0..<times { await hopMainQueue() }
    }

    func testOpenCodeReadinessTellsMissingProgramFailedEmptyAndListedApartWithoutATest() async {
        let settings = AppSettings(defaults: makeDefaults(label: "opencode-readiness"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let lists = PendingLists(initialState: [])
        let tests = PendingTests(initialState: [])
        let state = makeOpenCodeState(lists: lists, tests: tests)
        let preset = ModelPreset.opencode
        func availability() -> LocalModelAvailability { state.localModelAvailability(for: preset, settings: settings) }
        func issue() -> ProviderDraftIssue? { state.localActivationIssue(for: preset, settings: settings, saved: settings) }
        let notInstalled = L10n.tr("opencode.error.not_installed")

        // Opening runs nothing, and the preset's default isn't ready unchecked.
        state.reset(for: preset, settings: settings)
        XCTAssertEqual(availability(), .notChecked)
        XCTAssertEqual(issue(), .notReady(L10n.format("provider.local.not_checked", preset.localizedTitle)))

        // No program, then a program that ran and failed: each with its own message, no account state made up.
        await listOpenCode(state, settings, keys: keys, lists: lists, answer: .failure(OpenCodeError.notInstalled))
        XCTAssertEqual(availability(), .serverUnavailable(notInstalled))
        XCTAssertEqual(issue(), .notReady(notInstalled))
        await listOpenCode(state, settings, keys: keys, lists: lists, answer: .failure(OpenCodeError.failed("list failed")))
        XCTAssertEqual(availability(), .serverUnavailable("list failed"))

        // An empty answer, then one without the default: neither makes the default ready, nor asks for a typed id.
        await listOpenCode(state, settings, keys: keys, lists: lists, answer: .success([]))
        XCTAssertEqual(availability(), .emptyList)
        XCTAssertNil(state.listError)
        XCTAssertEqual(UIProviderSetup(preset: preset, settings: settings, keys: keys, state: state).modelOptions, [])
        XCTAssertEqual(issue(), .notReady(L10n.tr("provider.opencode.empty_list")))
        await listOpenCode(state, settings, keys: keys, lists: lists,
                           answer: .success(["mimo-v2.6-flash-free", "github-copilot/gpt-5.4-mini"]))
        XCTAssertEqual(issue(), .notReady(L10n.format("provider.opencode.model_missing", preset.defaultModel)))

        // Models from the same list, one after another: no new list and no test ("x" is "opencode/x").
        settings.setRememberedModel("opencode/mimo-v2.6-flash-free", for: preset.id)
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"))
        settings.setRememberedModel("github-copilot/gpt-5.4-mini", for: preset.id)
        XCTAssertEqual(availability(), .listed("github-copilot/gpt-5.4-mini"))
        XCTAssertNil(issue())
        XCTAssertEqual(lists.withLock { $0.count }, 4)
        XCTAssertEqual(tests.withLock { $0.count }, 0)
        // A "-free" id promises no price: the detail says only that OpenCode's provider decides.
        let detail = ModelChoice.named("opencode/mimo-v2.6-flash-free").detail
        XCTAssertTrue(detail.contains(L10n.tr("model.cost.opencode")), detail)
    }

    func testOpenCodeCancelNewerListModelChangeAndCloseNeverBringBackALateAnswer() async {
        let settings = AppSettings(defaults: makeDefaults(label: "opencode-late"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        settings.setRememberedModel("mimo-v2.6-flash-free", for: "opencode")
        let keys = makeIsolatedKeyStore(settings: settings)
        let lists = PendingLists(initialState: [])
        let tests = PendingTests(initialState: [])
        let state = makeOpenCodeState(lists: lists, tests: tests)
        func availability() -> LocalModelAvailability { state.localModelAvailability(for: .opencode, settings: settings) }
        state.reset(for: .opencode, settings: settings)

        // Cancelled: no list counts, its late answer is dropped.
        await requestOpenCodeList(state, settings, keys: keys, lists: lists, count: 1)
        state.cancelModelRefresh()
        XCTAssertEqual(availability(), .notChecked)
        lists.withLock { $0[0] }.reply.resume(returning: ["mimo-v2.6-flash-free"])
        await hopMainQueue(times: 10)
        XCTAssertEqual(state.fetchedModels, [])
        XCTAssertEqual(availability(), .notChecked)

        // Retried twice: the newer list wins, the older one's late failure is dropped.
        await requestOpenCodeList(state, settings, keys: keys, lists: lists, count: 2)
        await requestOpenCodeList(state, settings, keys: keys, lists: lists, count: 3)
        lists.withLock { $0[2] }.reply.resume(returning: ["mimo-v2.6-flash-free", "hy4-flash-free"])
        await waitUntil { !state.refreshing }
        lists.withLock { $0[1] }.reply.resume(throwing: OpenCodeError.notInstalled)
        await hopMainQueue(times: 10)
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"))

        // Another model drops only the test: its late reply stays dropped after going back; the list stays.
        state.testDraft(for: .opencode, settings: settings, keys: keys)
        await waitUntil { tests.withLock { $0.count } == 1 }
        settings.setRememberedModel("hy4-flash-free", for: "opencode")
        state.modelOptionsChanged()
        settings.setRememberedModel("mimo-v2.6-flash-free", for: "opencode")
        state.modelOptionsChanged()
        tests.withLock { $0[0] }.resume(returning: ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok"))
        await hopMainQueue(times: 10)
        XCTAssertNil(state.testResult(for: "mimo-v2.6-flash-free"))
        XCTAssertFalse(state.testing)
        XCTAssertEqual(availability(), .listed("mimo-v2.6-flash-free"))

        // Closing stops the running list; its late answer is dropped, and opening again runs nothing.
        await requestOpenCodeList(state, settings, keys: keys, lists: lists, count: 4)
        state.cancelPendingOperations()
        XCTAssertFalse(state.refreshing)
        XCTAssertEqual(availability(), .notChecked)
        lists.withLock { $0[3] }.reply.resume(throwing: OpenCodeError.notInstalled)
        await hopMainQueue(times: 10)
        XCTAssertEqual(availability(), .notChecked)
        state.reset(for: .opencode, settings: settings)
        XCTAssertEqual(lists.withLock { $0.count }, 4)
        XCTAssertEqual(tests.withLock { $0.count }, 1)
    }

    func testActiveOpenCodeModelNeedsNoListToOpenButAMissingProgramOrAnotherModelStopsUse() async {
        let saved = AppSettings(defaults: makeDefaults(label: "opencode-saved"), preferredLanguages: ["en-US"])
        saved.activateAI(model: "opencode/mimo-v2.6-flash-free")
        let draft = AppSettings(defaults: makeDefaults(label: "opencode-draft"), preferredLanguages: ["en-US"])
        draft.activateAI(model: "opencode/mimo-v2.6-flash-free")
        let keys = makeIsolatedKeyStore(settings: draft)
        let lists = PendingLists(initialState: [])
        let state = makeOpenCodeState(lists: lists, tests: PendingTests(initialState: []))
        func issue() -> ProviderDraftIssue? { state.localActivationIssue(for: .opencode, settings: draft, saved: saved) }
        state.reset(for: .opencode, settings: draft)

        XCTAssertNil(issue())
        XCTAssertEqual(lists.withLock { $0.count }, 0)
        draft.model = "opencode/hy4-flash-free"
        XCTAssertEqual(issue(), .notReady(L10n.format("provider.local.not_checked", ModelPreset.opencode.localizedTitle)))
        // A refresh running or finding no program stops even the model in use, which stays saved and selected.
        draft.model = "opencode/mimo-v2.6-flash-free"
        await requestOpenCodeList(state, draft, keys: keys, lists: lists, count: 1)
        XCTAssertEqual(issue(), .notReady(L10n.format("provider.local.loading", ModelPreset.opencode.localizedTitle)))
        lists.withLock { $0[0] }.reply.resume(throwing: OpenCodeError.notInstalled)
        await waitUntil { !state.refreshing }
        XCTAssertEqual(issue(), .notReady(L10n.tr("opencode.error.not_installed")))
        draft.model = "opencode/hy4-flash-free"
        XCTAssertEqual(issue(), .notReady(L10n.tr("opencode.error.not_installed")))
        XCTAssertTrue(saved.isAIActivated)
        XCTAssertEqual(saved.model, "opencode/mimo-v2.6-flash-free")
        // An answer that leaves the model in use out stops it too.
        draft.model = "opencode/mimo-v2.6-flash-free"
        await listOpenCode(state, draft, keys: keys, lists: lists, answer: .success(["hy4-flash-free"]))
        XCTAssertEqual(issue(), .notReady(L10n.format("provider.opencode.model_missing", "mimo-v2.6-flash-free")))
        XCTAssertEqual(UIProviderSetupState.listedModel(.opencode, matching: "opencode/hy4-flash-free", in: ["hy4-flash-free"]),
                       "hy4-flash-free")
    }

    func testOpenCodeIsUsedFromSettingsAndTheBannerOnlyWithTheProgramFoundAndItsModelListed() async {
        let settings = AppSettings(defaults: makeDefaults(label: "opencode-center"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let lists = PendingLists(initialState: [])
        let tests = OSAllocatedUnfairLock(initialState: 0)
        let center = makeLocalCenter(settings: settings, keys: keys, lists: lists, tests: tests)
        let title = ModelPreset.opencode.localizedTitle
        center.inspectProvider("opencode")

        // Opening runs nothing; using needs a list, saving the inactive service doesn't.
        assertUseRefused(center, settings, message: L10n.format("provider.local.not_checked", title))
        XCTAssertNil(center.draftCommitIssue(activating: false))
        // The shared editor, also compact (onboarding): Refresh models, no options and no test before a list.
        XCTAssertTrue(UIProviderSetup(preset: .opencode, settings: center.draftSettings, keys: keys,
                                      state: center.providerState, compact: true).showsRefreshModels)
        XCTAssertEqual(editor(center, .opencode, keys: keys).modelOptions, [])
        assertTestBlocked(center, .opencode, keys: keys, tests: tests)
        await requestList(center, .opencode, keys: keys, lists: lists, count: 1)
        await answer(center, lists, 0, with: .failure(OpenCodeError.notInstalled))
        assertUseRefused(center, settings, message: L10n.tr("opencode.error.not_installed"))
        XCTAssertEqual(editor(center, .opencode, keys: keys).modelOptions, [])
        assertTestBlocked(center, .opencode, keys: keys, tests: tests)
        await requestList(center, .opencode, keys: keys, lists: lists, count: 2)
        await answer(center, lists, 1, with: .success(["mimo-v2.6-flash-free", "opencode/mimo-v2.6-flash-free"]))
        assertUseRefused(center, settings,
                         message: L10n.format("provider.opencode.model_missing", ModelPreset.opencode.defaultModel))
        // The list as listed, its alias once, and not the default that isn't on it.
        XCTAssertEqual(editor(center, .opencode, keys: keys).modelOptions, ["mimo-v2.6-flash-free"])
        assertTestBlocked(center, .opencode, keys: keys, tests: tests)
        center.draftSettings.model = "opencode/mimo-v2.6-flash-free"
        XCTAssertTrue(center.canActivateInspectedProvider)
        XCTAssertNil(editor(center, .opencode, keys: keys).testBlocker, "Picked through its alias, the listed model may be tested")

        // A cancelled refresh leaves nothing to use, and its late answer doesn't bring the list back.
        await requestList(center, .opencode, keys: keys, lists: lists, count: 3)
        center.providerState.cancelModelRefresh()
        assertUseRefused(center, settings, message: L10n.format("provider.local.not_checked", title))
        XCTAssertEqual(editor(center, .opencode, keys: keys).modelOptions, [])
        assertTestBlocked(center, .opencode, keys: keys, tests: tests)
        lists.withLock { $0[2] }.reply.resume(returning: ["mimo-v2.6-flash-free"])
        await settleMainQueue(center)
        assertUseRefused(center, settings, message: L10n.format("provider.local.not_checked", title))

        await requestList(center, .opencode, keys: keys, lists: lists, count: 4)
        await answer(center, lists, 3, with: .success(["mimo-v2.6-flash-free"]))
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.model, "opencode/mimo-v2.6-flash-free")

        // In use now: a refresh that finds no program refuses "Save and use" and keeps the saved choice.
        await requestList(center, .opencode, keys: keys, lists: lists, count: 5)
        await answer(center, lists, 4, with: .failure(OpenCodeError.notInstalled))
        assertUseRefused(center, settings, message: L10n.tr("opencode.error.not_installed"),
                         model: "opencode/mimo-v2.6-flash-free")
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(tests.withLock { $0 }, 0)

        // The Settings banner has no list: it never uses an OpenCode model by itself.
        let skipped = AppSettings(defaults: makeDefaults(label: "opencode-banner"), preferredLanguages: ["en-US"])
        skipped.skipAI()
        skipped.model = "opencode/mimo-v2.6-flash-free"
        XCTAssertFalse(SettingsAISectionView.canExplicitlyActivate(settings: skipped, keys: keys, claudeReady: true, codexStatus: nil))
        XCTAssertFalse(SettingsAISectionView.explicitlyActivateIfAllowed(settings: skipped, keys: keys, claudeReady: true,
                                                                        codexStatus: nil))
        XCTAssertTrue(skipped.isAISkipped)
    }

    // MARK: - List of connections (#11)

    private func entry(_ id: String) throws -> ProviderCatalogEntry { try XCTUnwrap(ProviderCatalog.entry(id: id)) }

    func testConnectionRowsComeFromTheBarsSourceAndKeepConfigurationProgramSessionAndHistoryApart() async throws {
        let defaults = makeDefaults(label: "rows-evidence")
        // A model remembered by 0.5.1, with nothing else.
        defaults.set(["openrouter": "moonshotai/kimi-k3"], forKey: "providerModels")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .english
        settings.activateAI(model: "openai/gpt-5.4-mini")
        let keys = makeIsolatedKeyStore(settings: settings)
        XCTAssertEqual(keys.save("sk-synthetic", for: "openai", address: settings.keyAddress(for: .openai)), .done)
        // What both bars read too: Codex's files are found, no other CLI's.
        settings.cliInstallCheck = { $0 == ModelPreset.codex.id }
        let status = CenterTestBox<CodexAccountStatus?>(nil)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: UIClaudeStatusModel { ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true) },
            providerState: UIProviderSetupState(
                testConnection: { _ in
                    requests.withLock { $0 += 1 }
                    return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
                },
                listProviderModels: { _, _ in
                    requests.withLock { $0 += 1 }
                    return []
                },
                openCodeSignIn: { .absent }
            ),
            codexStatusProvider: { status.value }
        )
        func badge(_ id: String) throws -> String { center.rowStatus(for: try entry(id)).badgeText }

        // History only: listed, said so, never "configured" or ready.
        XCTAssertEqual(try badge("openrouter"), L10n.tr("provider.status.used_unchecked"))
        // The program alone: detected, not signed in. A saved choice: configured, still not signed in. Only a session
        // read now confirms it.
        XCTAssertEqual(try badge("codex"), L10n.tr("provider.status.detected"))
        settings.markProviderSaved("codex")
        XCTAssertEqual(try badge("codex"), L10n.tr("provider.status.configured"))
        XCTAssertNotEqual(center.rowStatus(for: try entry("codex")).tone, .positive)
        status.value = .chatGPT
        XCTAssertEqual(try badge("codex"), L10n.tr("codex.status.chatgpt"))
        XCTAssertEqual(center.rowStatus(for: try entry("codex")).tone, .positive)
        status.value = nil

        // LM Studio's key saved for its previous address: repair first, nothing is listed or tested.
        let addressA = "http://192.168.1.50:1234/v1"
        XCTAssertTrue(settings.setBaseURL(addressA, for: .lmstudio))
        XCTAssertEqual(keys.save("sk-local", for: "lmstudio", address: settings.keyAddress(for: .lmstudio)), .done)
        settings.setRememberedModel("qwen3.5-7b", for: "lmstudio")
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.60:1234/v1", for: .lmstudio))
        XCTAssertTrue(keys.status(for: "lmstudio", address: settings.keyAddress(for: .lmstudio)).blocksRequests)
        XCTAssertEqual(try badge("lmstudio"), L10n.tr("provider.status.key_attention"))
        XCTAssertEqual(center.rowStatus(for: try entry("lmstudio")).tone, .warning)

        // Untouched services are only in the catalog; the active one is above the list.
        XCTAssertEqual(try badge("gemini"), L10n.tr("provider.status.needs_key"))
        XCTAssertEqual(center.activeEntry?.id, "openai")
        let listed = center.otherConnectionEntries.map(\.id)
        XCTAssertEqual(listed, ["codex", "lmstudio", "openrouter"])
        // The same list as both bars' menus (plus the active provider there).
        let menu = settings.modelMenuSections(keys: keys).map(\.id)
        XCTAssertEqual(Set(menu), Set(listed + ["openai"]))

        // Claude Code checked signed in in this window: its row and editor say so, but neither this list nor the
        // bars gain it from one window's check alone.
        center.claude.recheck()
        await waitUntil { center.claude.isReady(for: settings.claudePath) }
        XCTAssertEqual(try badge(AppSettings.claudeProviderID), L10n.tr("provider.status.ready"))
        XCTAssertEqual(center.otherConnectionEntries.map(\.id), listed)
        XCTAssertFalse(settings.modelMenuSections(keys: keys).contains { $0.id == AppSettings.claudeProviderID })
        XCTAssertFalse(center.hideProvider(AppSettings.claudeProviderID), "Not on the list: nothing to hide")
        XCTAssertEqual(requests.withLock { $0 }, 0)
        XCTAssertEqual(settings.model, "openai/gpt-5.4-mini")
    }

    func testHidingKeepsEverythingSurvivesARestartAndOnlyASaveOrAUseRestoresIt() throws {
        let defaults = makeDefaults(label: "hide-restore")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .english
        settings.activateAI(model: "sonnet")
        let storage = InMemoryAPIKeyStorage()
        func keyStore(_ owner: AppSettings) -> APIKeyStore {
            APIKeyStore(storage: storage, allowsEnvironment: false, environment: { [:] },
                        address: { [weak owner] in owner?.keyAddress(for: $0) })
        }
        let keys = keyStore(settings)
        let address = settings.keyAddress(for: .openai)
        XCTAssertEqual(keys.save("sk-synthetic", for: "openai", address: address), .done)
        settings.setRememberedModel("gpt-5.4-mini", for: "openai")
        let center = makeAnsweringCenter(settings: settings, keys: keys)
        XCTAssertTrue(center.otherConnectionEntries.contains { $0.id == "openai" })

        // Hidden: off the list and both bars, in the catalog as hidden; key and model untouched.
        XCTAssertTrue(center.hideProvider("openai"))
        XCTAssertFalse(center.otherConnectionEntries.contains { $0.id == "openai" })
        XCTAssertFalse(settings.modelMenuSections(keys: keys, codexInstalled: false).contains { $0.id == "openai" })
        XCTAssertEqual(center.rowStatus(for: try entry("openai")).badgeText, L10n.tr("provider.status.hidden"))
        XCTAssertEqual(keys.status(for: "openai", address: address), .present)
        XCTAssertEqual(settings.lastModel(for: .openai), "gpt-5.4-mini")
        XCTAssertFalse(center.hideProvider("openai"), "Not on the list any more: nothing to hide")

        // After a restart: still hidden, nothing lost.
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        let reloadedKeys = keyStore(reloaded)
        XCTAssertTrue(reloaded.isProviderHidden("openai"))
        XCTAssertNil(reloaded.connectionEvidence(for: "openai", keys: reloadedKeys))
        XCTAssertEqual(reloadedKeys.status(for: "openai", address: address), .present)
        XCTAssertEqual(reloaded.lastModel(for: .openai), "gpt-5.4-mini")

        // Browsing it in the catalog and discarding an edit restore nothing; neither does a refused save.
        center.inspectProvider("openai")
        center.providerState.keyDraft = "sk-other-synthetic"
        center.requestBackToHub()
        XCTAssertEqual(center.pendingDiscardAction, .backToHub)
        center.confirmDiscard()
        XCTAssertTrue(settings.isProviderHidden("openai"))
        center.inspectProvider("openai")
        center.draftSettings.setImageMode(.never, for: .openai)
        settings.isConnectionInUse = { $0 == "openai" }
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertTrue(settings.isProviderHidden("openai"))
        settings.isConnectionInUse = { _ in false }

        // Saved from the catalog: listed again, still inactive.
        XCTAssertTrue(center.saveConfiguration())
        XCTAssertFalse(settings.isProviderHidden("openai"))
        XCTAssertEqual(settings.imageMode(for: .openai), .never)
        XCTAssertEqual(settings.model, "sonnet")
        center.requestBackToHub()
        XCTAssertTrue(center.otherConnectionEntries.contains { $0.id == "openai" })

        // Restore alone lists it again without a save or a use.
        XCTAssertTrue(center.hideProvider("openai"))
        center.restoreProvider("openai")
        XCTAssertFalse(settings.isProviderHidden("openai"))
        XCTAssertTrue(settings.modelMenuSections(keys: keys, codexInstalled: false).contains { $0.id == "openai" })
        XCTAssertEqual(settings.model, "sonnet")

        // Used from the bar: listed again too.
        XCTAssertTrue(center.hideProvider("openai"))
        settings.activateAI(model: "openai/gpt-5.4-mini")
        XCTAssertFalse(settings.isProviderHidden("openai"))
        XCTAssertEqual(center.activeEntry?.id, "openai")
    }

    func testHideIsRefusedForAServiceThatBecameActiveOrBusyMeanwhileAndForOneNotOnTheList() {
        let settings = AppSettings(defaults: makeDefaults(label: "hide-refused"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        XCTAssertEqual(keys.save("sk-synthetic", for: "openai", address: settings.keyAddress(for: .openai)), .done)
        let center = makeAnsweringCenter(settings: settings, keys: keys)
        XCTAssertTrue(center.otherConnectionEntries.contains { $0.id == "openai" })

        // The bar uses OpenAI before the click on "Hide from list" reaches the center: refused, nothing hidden.
        settings.activateAI(model: "openai/gpt-5.4-mini")
        XCTAssertFalse(center.hideProvider("openai"))
        XCTAssertFalse(settings.isProviderHidden("openai"))
        XCTAssertEqual(center.activeEntry?.id, "openai")

        // Inactive again, but a running task uses it: refused too.
        settings.activateAI(model: "sonnet")
        settings.isConnectionInUse = { $0 == "openai" }
        XCTAssertFalse(center.hideProvider("openai"))
        XCTAssertFalse(settings.isProviderHidden("openai"))
        settings.isConnectionInUse = { _ in false }

        // Not on the list (never set up) or no such service: nothing to hide.
        XCTAssertFalse(center.hideProvider("gemini"))
        XCTAssertFalse(center.hideProvider("not-a-provider"))
        XCTAssertFalse(settings.isProviderHidden("gemini"))
        XCTAssertTrue(center.hideProvider("openai"))
    }

    func testBarReentryToTheSameProviderAsksThenKeepsTheDraftOrOpensWhatIsSavedNow() async throws {
        let settings = AppSettings(defaults: makeDefaults(label: "bar-same-provider"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        XCTAssertTrue(settings.setBaseURL(serverA, for: .customOpenAI))
        settings.setRememberedModel("m", for: "custom-openai")
        let keys = makeIsolatedKeyStore(settings: settings)
        let controller = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus(cliPath: "/usr/local/bin/claude", version: "2.1.0", loggedIn: true) },
            permissions: AIProviderTestPermissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: AIProviderTestRegistrar()),
            keys: keys,
            codexStatusProvider: { nil },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok") },
                    listProviderModels: { _, _ in ["m"] })
            },
            autosavesFrame: false
        )
        let window = controller.windowForTesting
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer { controller.forceCloseForTesting() }
        let center = controller.aiCenterForTesting

        controller.navigateToAI(.provider("custom-openai"))
        center.providerState.keyDraft = "sk-synthetic-draft"
        center.draftSettings.setImageMode(.never, for: .customOpenAI)
        XCTAssertTrue(center.hasUnsavedChanges)
        // Another window saves address B meanwhile.
        XCTAssertTrue(settings.setBaseURL(serverB, for: .customOpenAI))

        // The bar asks for the same service: asked first.
        controller.navigateToAI(.provider("custom-openai"))
        XCTAssertEqual(controller.pendingAIDiscardAction, .navigateAI(.provider("custom-openai")))
        XCTAssertEqual(controller.inspectedAIProviderID, "custom-openai")

        // Keep editing: the draft and its key stay; the newer save stays protected.
        center.cancelDiscard()
        await settleMainQueue(center)
        XCTAssertEqual(center.providerState.keyDraft, "sk-synthetic-draft")
        XCTAssertEqual(center.draftSettings.imageMode(for: .customOpenAI), .never)
        XCTAssertEqual(center.providerState.baseURLDraft, serverA)
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        XCTAssertEqual(settings.providerBaseURLs["custom-openai"], serverB)
        XCTAssertEqual(keys.status(for: "custom-openai", address: try XCTUnwrap(URL(string: serverA))), .absent)
        XCTAssertEqual(keys.status(for: "custom-openai", address: try XCTUnwrap(URL(string: serverB))), .absent)

        // Asked again and discarded: the typed key is gone and the service opens as saved now.
        controller.navigateToAI(.provider("custom-openai"))
        XCTAssertEqual(controller.pendingAIDiscardAction, .navigateAI(.provider("custom-openai")))
        center.confirmDiscard()
        XCTAssertNil(controller.pendingAIDiscardAction)
        XCTAssertEqual(controller.inspectedAIProviderID, "custom-openai")
        XCTAssertEqual(center.providerState.keyDraft, "")
        XCTAssertEqual(center.providerState.baseURLDraft, serverB)
        XCTAssertEqual(center.draftSettings.imageMode(for: .customOpenAI), settings.imageMode(for: .customOpenAI))
        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertFalse(center.hasConflictingSavedChange)
        XCTAssertNil(center.saveError)

        // Nothing unsaved: the bar asking again just keeps it open.
        controller.navigateToAI(.provider("custom-openai"))
        XCTAssertNil(controller.pendingAIDiscardAction)
        XCTAssertEqual(controller.inspectedAIProviderID, "custom-openai")
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testCodexIsUsedOnlyWithASessionReadNowAndAnotherAccountProtectsAnEditedDraft() async throws {
        let settings = AppSettings(defaults: makeDefaults(label: "codex-live-account"), preferredLanguages: ["en-US"])
        settings.activateAI(model: "sonnet")
        let keys = makeIsolatedKeyStore(settings: settings)
        let account = CenterTestBox<UInt64>(2)
        let status = CenterTestBox<CodexAccountStatus?>(.chatGPT)
        let notifications = NotificationCenter()
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: keys,
            claude: UIClaudeStatusModel { ClaudeStatus() },
            providerState: UIProviderSetupState(
                testConnection: { _ in
                    requests.withLock { $0 += 1 }
                    return ModelConnectionTest(ok: true, firstTokenMs: 1, totalMs: 2, message: "ok")
                },
                listProviderModels: { _, _ in
                    requests.withLock { $0 += 1 }
                    return []
                },
                codexAccount: { (revision: account.value, signedIn: status.value == .chatGPT) },
                openCodeSignIn: { .absent },
                notifications: notifications
            ),
            codexStatusProvider: { status.value },
            codexAccount: { CodexAccountMark(revision: account.value, signedIn: status.value == .chatGPT) },
            notifications: notifications
        )
        let saved = ProviderConfigSnapshot(settings, providerID: "codex")
        center.inspectProvider("codex")
        XCTAssertTrue(center.canActivateInspectedProvider)

        // Signed out in a terminal, before any notice: read now, so nothing is used and the row isn't ready.
        status.value = .signedOut
        XCTAssertFalse(center.canActivateInspectedProvider)
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertNotNil(center.saveError)
        XCTAssertNotEqual(center.rowStatus(for: try entry("codex")).tone, .positive)
        XCTAssertEqual(settings.model, "sonnet")

        // Another account, with ChatGPT again, while the draft holds an edit: a change made elsewhere, before and after
        // its notice and the return to the app. The edit stays, nothing is written.
        status.value = .chatGPT
        center.providerState.customModel = "gpt-6.4-preview"
        XCTAssertTrue(center.hasUnsavedChanges)
        let editedDraft = center.draftSettings
        account.value = 3
        XCTAssertTrue(center.hasConflictingSavedChange)
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, L10n.tr("provider.detail.changed_elsewhere"))
        notifications.post(name: CodexAccountTracker.didChange, object: nil)
        notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await settleMainQueue(center)
        XCTAssertTrue(center.draftSettings === editedDraft)
        XCTAssertEqual(center.providerState.customModel, "gpt-6.4-preview")
        XCTAssertFalse(center.saveAndActivate())
        XCTAssertEqual(ProviderConfigSnapshot(settings, providerID: "codex"), saved)
        XCTAssertEqual(settings.model, "sonnet")

        // Discarded and opened again: the account there is now is the starting point, and its session allows use.
        center.requestBackToHub()
        XCTAssertEqual(center.pendingDiscardAction, .backToHub)
        center.confirmDiscard()
        center.inspectProvider("codex")
        XCTAssertFalse(center.hasConflictingSavedChange)
        XCTAssertTrue(center.saveAndActivate())
        XCTAssertEqual(settings.providerID, "codex")

        // Without edits, another account on the return to the app is followed without a question or a write.
        let modelInUse = settings.model
        account.value = 4
        XCTAssertTrue(center.hasConflictingSavedChange)
        notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await settleMainQueue(center)
        XCTAssertFalse(center.hasConflictingSavedChange)
        XCTAssertFalse(center.hasUnsavedChanges)
        XCTAssertNil(center.pendingDiscardAction)
        XCTAssertEqual(settings.model, modelInUse)
        XCTAssertEqual(requests.withLock { $0 }, 0, "Nothing is listed or tested on its own")
    }

    func testInterfaceLanguageChangesWithoutARestartRedrawRowsAndSayAStopMessageAgain() async throws {
        let settings = AppSettings(defaults: makeDefaults(label: "live-language"), preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .english
        settings.activateAI(model: "sonnet")
        settings.markProviderSaved("openai")
        let keys = makeIsolatedKeyStore(settings: settings)
        let center = makeAnsweringCenter(settings: settings, keys: keys)
        let english = InterfaceLanguage.english.resolved(), polish = InterfaceLanguage.polish.resolved()
        XCTAssertEqual(center.rowStatus(for: try entry("openai")).badgeText, L10n.tr("provider.status.needs_key", language: english))

        // "Use model" without a key stops, in English.
        center.inspectProvider("openai")
        center.draftSettings.setImageMode(.never, for: .openai)
        XCTAssertFalse(center.saveAndActivate())
        let englishStop = try XCTUnwrap(center.saveError)
        await settleMainQueue(center)

        // Polish now, without a restart: the same stop, said again in Polish; the draft and the saved settings stay.
        settings.interfaceLanguage = .polish
        await waitUntil { center.saveError != englishStop }
        let polishStop = try XCTUnwrap(center.saveError)
        let expected = center.draftCommitIssue(activating: true)?.message
            ?? center.providerState.draftSetupProblem(for: .openai, settings: center.draftSettings, keys: keys, menubarHint: true)
        XCTAssertEqual(polishStop, expected)
        XCTAssertEqual(center.rowStatus(for: try entry("openai")).badgeText, L10n.tr("provider.status.needs_key", language: polish))
        XCTAssertEqual(center.inspectedProviderID, "openai")
        XCTAssertTrue(center.hasUnsavedChanges)
        XCTAssertEqual(center.draftSettings.imageMode(for: .openai), .never)
        XCTAssertEqual(settings.model, "sonnet")

        // A message of its own follows the language at once.
        settings.isConnectionInUse = { $0 == "openai" }
        XCTAssertFalse(center.saveConfiguration())
        XCTAssertEqual(center.saveError, L10n.tr("provider.key.in_use", language: polish))
        settings.interfaceLanguage = .english
        XCTAssertEqual(center.saveError, L10n.tr("provider.key.in_use", language: english))
    }

    // MARK: - Other connections hover regression

    /// Verifies that hovering a row in Settings → AI → Other connections keeps an opaque graphite card surface with a
    /// subtle consistent lift, separates hovering the sibling "Ukryj" button from hovering the card, keeps layout frames
    /// and the neighbor card unchanged (no layout animation or collision), and never alters the selected model.
    /// Exports two synthetic hover previews (`ai-other-connections-hover-card.png` and
    /// `ai-other-connections-hover-hide.png`) when `GLIDE_AI_CENTER_PREVIEWS` names a folder.
    func testOtherConnectionsHoverSeparatesCardAndHideButtonWithoutShiftingLayoutOrModel() async throws {
        XCTAssertEqual(AIProviderRowHoverState.resolve(primaryHovered: false, secondaryHovered: false), .none)
        XCTAssertEqual(AIProviderRowHoverState.resolve(primaryHovered: true, secondaryHovered: false), .card)
        XCTAssertEqual(AIProviderRowHoverState.resolve(primaryHovered: false, secondaryHovered: true), .secondaryAction)
        XCTAssertEqual(AIProviderRowHoverState.resolve(primaryHovered: true, secondaryHovered: true), .secondaryAction)

        let previewFolder = try aiCenterPreviewFolder()
        let defaults = makeDefaults(label: "other-connections-hover")
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.interfaceLanguage = .polish
        settings.activateAI(model: "sonnet")
        settings.markProviderSaved("openai")
        XCTAssertTrue(settings.setBaseURL("http://127.0.0.1:11434", for: .ollama))
        let keys = makeIsolatedKeyStore(settings: settings)
        XCTAssertEqual(keys.save("sk-synthetic", for: "openai", address: settings.keyAddress(for: .openai)), .done)
        let center = makeAnsweringCenter(settings: settings, keys: keys)

        let openaiEntry = try entry("openai")
        let ollamaEntry = try entry("ollama")
        let openaiStatus = center.rowStatus(for: openaiEntry)
        let ollamaStatus = center.rowStatus(for: ollamaEntry)
        let hideTitle = L10n.tr("provider.center.action.hide", language: .polish)
        let hideOpenAILabel = L10n.format("provider.center.action.hide.a11y", language: .polish, openaiEntry.localizedTitle)
        let hideOllamaLabel = L10n.format("provider.center.action.hide.a11y", language: .polish, ollamaEntry.localizedTitle)
        let hideHint = L10n.tr("provider.center.action.hide.hint", language: .polish)
        let openaiPrimaryLabel = "\(openaiEntry.localizedTitle), \(openaiStatus.badgeText)"
        let ollamaPrimaryLabel = "\(ollamaEntry.localizedTitle), \(ollamaStatus.badgeText)"

        var primaryClicks = 0
        var hideClicks = 0
        let size = NSSize(width: 560, height: 196)

        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            NSApplication.shared.appearance = nil
        }

        struct RenderedHoverState {
            let openaiFrame: NSRect
            let hideFrame: NSRect
            let ollamaFrame: NSRect
            let openaiCardLuminance: CGFloat
            let ollamaCardLuminance: CGFloat
            let hideButtonLuminance: CGFloat
            let openaiCardAlpha: CGFloat
            let canvasLuminance: CGFloat
        }

        func sampleColor(in rep: NSBitmapImageRep, bounds: NSRect, pointInWindow: NSPoint) throws -> NSColor {
            let scaleX = CGFloat(rep.pixelsWide) / bounds.width
            let scaleY = CGFloat(rep.pixelsHigh) / bounds.height
            let px = min(max(0, Int(round(pointInWindow.x * scaleX))), rep.pixelsWide - 1)
            let py = min(max(0, Int(round((bounds.height - pointInWindow.y) * scaleY))), rep.pixelsHigh - 1)
            let raw = try XCTUnwrap(rep.colorAt(x: px, y: py))
            return try XCTUnwrap(raw.usingColorSpace(.sRGB))
        }

        func luminance(_ color: NSColor) -> CGFloat {
            (color.redComponent + color.greenComponent + color.blueComponent) / 3
        }

        func render(firstHover: AIProviderRowHoverState, previewName: String?) async throws -> RenderedHoverState {
            let view = VStack(alignment: .leading, spacing: 10) {
                Text(L10n.tr("provider.center.other_connections", language: .polish))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                VStack(spacing: 6) {
                    AIProviderConnectionRow(
                        entry: openaiEntry,
                        status: openaiStatus,
                        secondaryAction: AIProviderRowSecondaryAction(
                            title: hideTitle,
                            accessibilityLabel: hideOpenAILabel,
                            accessibilityHint: hideHint,
                            action: { hideClicks += 1 }
                        ),
                        previewHoverState: firstHover,
                        action: { primaryClicks += 1 }
                    )
                    AIProviderConnectionRow(
                        entry: ollamaEntry,
                        status: ollamaStatus,
                        secondaryAction: AIProviderRowSecondaryAction(
                            title: hideTitle,
                            accessibilityLabel: hideOllamaLabel,
                            accessibilityHint: hideHint,
                            action: { hideClicks += 1 }
                        ),
                        previewHoverState: .none,
                        action: { primaryClicks += 1 }
                    )
                }
            }
            .padding(16)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(SettingsTheme.canvas)
            .environment(\.colorScheme, .dark)

            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = SettingsTheme.nsCanvas
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            host.layoutSubtreeIfNeeded()

            await waitUntil {
                host.layoutSubtreeIfNeeded()
                let labels = self.accessibleLayoutNodes(in: window).compactMap(\.label)
                return labels.contains(openaiPrimaryLabel)
                    && labels.contains(hideOpenAILabel)
                    && labels.contains(ollamaPrimaryLabel)
            }
            host.layoutSubtreeIfNeeded()

            let nodes = accessibleLayoutNodes(in: window)
            let openaiNode = try XCTUnwrap(nodes.first { $0.label == openaiPrimaryLabel })
            let hideNode = try XCTUnwrap(nodes.first { $0.label == hideOpenAILabel })
            let ollamaNode = try XCTUnwrap(nodes.first { $0.label == ollamaPrimaryLabel })

            let bounds = host.bounds
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
            host.cacheDisplay(in: bounds, to: rep)

            if let previewName {
                try exportPreview(of: window, size: size, named: previewName, to: previewFolder)
            }

            // Sample the 9 pt top interior padding of each card (free of text/badges) and the top interior of "Ukryj".
            let openaiCardColor = try sampleColor(in: rep, bounds: bounds,
                                                  pointInWindow: NSPoint(x: openaiNode.frame.midX, y: openaiNode.frame.maxY - 4))
            let ollamaCardColor = try sampleColor(in: rep, bounds: bounds,
                                                  pointInWindow: NSPoint(x: ollamaNode.frame.midX, y: ollamaNode.frame.maxY - 4))
            let hideButtonColor = try sampleColor(in: rep, bounds: bounds,
                                                  pointInWindow: NSPoint(x: hideNode.frame.midX, y: hideNode.frame.maxY - 2.5))
            let canvasColor = try sampleColor(in: rep, bounds: bounds,
                                              pointInWindow: NSPoint(x: 4, y: 4))

            return RenderedHoverState(
                openaiFrame: openaiNode.frame,
                hideFrame: hideNode.frame,
                ollamaFrame: ollamaNode.frame,
                openaiCardLuminance: luminance(openaiCardColor),
                ollamaCardLuminance: luminance(ollamaCardColor),
                hideButtonLuminance: luminance(hideButtonColor),
                openaiCardAlpha: openaiCardColor.alphaComponent,
                canvasLuminance: luminance(canvasColor)
            )
        }

        let resting = try await render(firstHover: .none, previewName: nil)
        let cardHovered = try await render(firstHover: .card, previewName: "ai-other-connections-hover-card.png")
        let hideHovered = try await render(firstHover: .secondaryAction, previewName: "ai-other-connections-hover-hide.png")

        // Opaque card surface (strictly lighter than the graphite canvas) with a subtle consistent lift on card hover.
        XCTAssertGreaterThanOrEqual(resting.openaiCardAlpha, 0.99)
        XCTAssertGreaterThanOrEqual(cardHovered.openaiCardAlpha, 0.99)
        XCTAssertGreaterThanOrEqual(hideHovered.openaiCardAlpha, 0.99)
        XCTAssertGreaterThan(resting.openaiCardLuminance, resting.canvasLuminance + 0.02, "resting card stays lighter than canvas")
        XCTAssertGreaterThan(cardHovered.openaiCardLuminance, resting.openaiCardLuminance + 0.02,
                             "card hover subtly brightens the opaque card instead of turning translucent")
        XCTAssertLessThan(cardHovered.openaiCardLuminance, 0.25, "card hover stays subtle dark graphite")

        // Hovering "Ukryj" brightens only the button while keeping the outer card at its resting tone.
        XCTAssertEqual(hideHovered.openaiCardLuminance, resting.openaiCardLuminance, accuracy: 0.012,
                       "hovering Ukryj must not highlight the card background")
        XCTAssertGreaterThan(hideHovered.hideButtonLuminance, resting.hideButtonLuminance + 0.04,
                             "hovering Ukryj gives a distinct button highlight")
        XCTAssertEqual(cardHovered.hideButtonLuminance, resting.hideButtonLuminance, accuracy: 0.012,
                       "hovering the card must not highlight Ukryj")

        // Neighbor card keeps resting tone and exact spacing (no collision or layout shift across hover states).
        XCTAssertEqual(cardHovered.ollamaCardLuminance, resting.ollamaCardLuminance, accuracy: 0.012)
        XCTAssertEqual(hideHovered.ollamaCardLuminance, resting.ollamaCardLuminance, accuracy: 0.012)
        for state in [cardHovered, hideHovered] {
            XCTAssertEqual(state.openaiFrame.minX, resting.openaiFrame.minX, accuracy: 1)
            XCTAssertEqual(state.openaiFrame.minY, resting.openaiFrame.minY, accuracy: 1)
            XCTAssertEqual(state.openaiFrame.width, resting.openaiFrame.width, accuracy: 1)
            XCTAssertEqual(state.openaiFrame.height, resting.openaiFrame.height, accuracy: 1)
            XCTAssertEqual(state.hideFrame.minX, resting.hideFrame.minX, accuracy: 1)
            XCTAssertEqual(state.hideFrame.width, resting.hideFrame.width, accuracy: 1)
            XCTAssertEqual(state.ollamaFrame.minY, resting.ollamaFrame.minY, accuracy: 1)
            XCTAssertEqual(state.ollamaFrame.height, resting.ollamaFrame.height, accuracy: 1)
            XCTAssertGreaterThanOrEqual(state.openaiFrame.minY - state.ollamaFrame.maxY, 5, "neighbor gap stays intact")
            XCTAssertGreaterThanOrEqual(state.hideFrame.minX - state.openaiFrame.maxX, 4, "Ukryj stays separated from primary hit area")
        }

        // Hovering never activates, hides, or changes the selected model.
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(settings.hiddenProviders.isEmpty)
        XCTAssertEqual(primaryClicks, 0)
        XCTAssertEqual(hideClicks, 0)
    }
}

/// A value the test changes while the code under test reads it through a closure.
@MainActor
private final class CenterTestBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
