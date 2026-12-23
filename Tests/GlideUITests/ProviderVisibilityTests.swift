import AppKit
import Combine
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// One list of connections for Settings and both bars' menus: why a provider is on it, hiding and restoring it,
/// and what counts as saving it (#11).
@MainActor
final class ProviderVisibilityTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var storage: InMemoryAPIKeyStorage!
    private var keys: APIKeyStore!

    override func setUp() {
        super.setUp()
        suite = "app.glide.tests.provider-visibility.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        storage = InMemoryAPIKeyStorage()
    }

    override func tearDown() {
        AppLocalization.shared.setSelection(.system)
        defaults.removePersistentDomain(forName: suite)
        keys = nil
        storage = nil
        defaults = nil
        super.tearDown()
    }

    /// Settings on the test's own preferences, with keys that never reach the Keychain or the environment.
    private func makeSettings() -> AppSettings {
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        keys = APIKeyStore(storage: storage, allowsEnvironment: false, environment: { [:] },
                           address: { [weak settings] in settings?.keyAddress(for: $0) })
        return settings
    }

    private func ids(_ settings: AppSettings) -> [String] {
        settings.modelMenuSections(keys: keys, codexInstalled: false).map(\.id)
    }

    private func usedEarlierTitle(_ preset: ModelPreset) -> String {
        "\(preset.localizedTitle) · \(L10n.tr("provider.status.used_unchecked"))"
    }

    /// Waits until the bar's menu satisfies `ready`, observed through its `@Published` sections (no fixed delay,
    /// nothing busy-waits); fails after `timeout` seconds.
    private func waitForMenu(_ panel: CommandPanelController, _ what: String, timeout: TimeInterval = 20,
                             file: StaticString = #filePath, line: UInt = #line,
                             until ready: @escaping ([ModelMenuSection]) -> Bool) async {
        let reached = expectation(description: what)
        reached.assertForOverFulfill = false
        // `@Published` hands each new value to its subscribers, the current one first.
        let watch = panel.model.$modelSections.sink { if ready($0) { reached.fulfill() } }
        await fulfillment(of: [reached], timeout: timeout)
        watch.cancel()
        XCTAssertTrue(ready(panel.model.modelSections), what, file: file, line: line)
    }

    // MARK: Evidence

    func testModelRememberedBefore060IsUsedEarlierUncheckedAndBrowsingAddsNothing() {
        defaults.set(["openrouter": "moonshotai/kimi-k3"], forKey: "providerModels")
        // A launch as the app does it: settings, then the one-time AI state (`AppDelegate` before any interaction).
        // A 0.5.1 profile with neither a saved model nor finished onboarding has no AI chosen.
        let settings = makeSettings()
        settings.persistMigratedAIActivationIfNeeded()
        XCTAssertEqual(settings.aiActivationState, .unconfigured)
        XCTAssertEqual(defaults.string(forKey: "aiActivationState"), AIActivationState.unconfigured.rawValue)

        XCTAssertEqual(settings.connectionEvidence(for: "openrouter", keys: keys), .previouslyUsed)
        let section = settings.modelMenuSections(keys: keys, codexInstalled: false).first { $0.id == "openrouter" }
        XCTAssertEqual(section?.evidence, .previouslyUsed)
        XCTAssertEqual(section?.title, usedEarlierTitle(.openrouter))
        XCTAssertTrue(section?.choices.contains { $0.id == "openrouter/moonshotai/kimi-k3" } ?? false)

        // Browsing another provider records a remembered model, which is no evidence, now or after a restart.
        settings.selectProvider("gemini")
        let browsed = settings.model
        XCTAssertEqual(ModelChoice.apiPreset(for: browsed)?.id, "gemini")
        XCTAssertNotNil(settings.providerModels["gemini"])
        XCTAssertNil(settings.connectionEvidence(for: "gemini", keys: keys))

        let reloaded = makeSettings()
        reloaded.persistMigratedAIActivationIfNeeded()
        XCTAssertEqual(reloaded.aiActivationState, .unconfigured, "the browsed model saved meanwhile is no activation")
        XCTAssertEqual(reloaded.model, browsed)
        XCTAssertEqual(reloaded.connectionEvidence(for: "openrouter", keys: keys), .previouslyUsed)
        XCTAssertNil(reloaded.connectionEvidence(for: "gemini", keys: keys))
        XCTAssertFalse(ids(reloaded).contains("gemini"))

        // A deliberate choice afterwards is: active now, a saved connection after another choice and a restart.
        reloaded.activateAI(model: browsed)
        XCTAssertEqual(reloaded.connectionEvidence(for: "gemini", keys: keys), .active)
        reloaded.activateAI(model: "sonnet")
        let chosen = makeSettings()
        chosen.persistMigratedAIActivationIfNeeded()
        XCTAssertEqual(chosen.aiActivationState, .activated)
        XCTAssertEqual(chosen.connectionEvidence(for: "gemini", keys: keys), .configured)
        XCTAssertEqual(chosen.connectionEvidence(for: "openrouter", keys: keys), .previouslyUsed)
    }

    func testEvidenceOrderAndWhatCountsAsConfigured() {
        defaults.set(["openai": "gpt-5.4-mini", "ollama": "llama3"], forKey: "providerModels")
        let settings = makeSettings()
        XCTAssertEqual(settings.connectionEvidence(for: "openai", keys: keys), .previouslyUsed)

        // A key makes it configured, whatever was remembered.
        XCTAssertEqual(keys.save("sk-test", for: "openai", address: settings.keyAddress(for: .openai)), .done)
        XCTAssertEqual(settings.connectionEvidence(for: "openai", keys: keys), .configured)

        // So does an address the user entered.
        XCTAssertTrue(settings.setBaseURL("http://macmini.local:11434", for: .ollama))
        XCTAssertEqual(settings.connectionEvidence(for: "ollama", keys: keys), .configured)

        // And a Claude Code path of the user's.
        XCTAssertNil(settings.connectionEvidence(for: AppSettings.claudeProviderID, keys: keys))
        settings.claudePath = "/opt/claude/bin/claude"
        XCTAssertEqual(settings.connectionEvidence(for: AppSettings.claudeProviderID, keys: keys), .configured)

        // Active wins over everything.
        settings.activateAI(model: "openai/gpt-5.4-mini")
        XCTAssertEqual(settings.connectionEvidence(for: "openai", keys: keys), .active)
        XCTAssertNil(settings.connectionEvidence(for: "not-a-provider", keys: keys))
    }

    func testCLIDetectionIsIsolatedFilesOnlyAndAskedOnlyWhenNeeded() {
        let settings = makeSettings()
        // Settings on other preferences than the app's never look at this Mac.
        XCTAssertFalse(settings.cliInstallCheck("codex"))
        XCTAssertFalse(settings.cliInstallCheck("opencode"))
        XCTAssertFalse(settings.cliInstallCheck(AppSettings.claudeProviderID))
        XCTAssertNil(settings.connectionEvidence(for: "opencode", keys: keys))

        var asked: [String] = []
        settings.cliInstallCheck = { id in asked.append(id); return id != "codex" }
        XCTAssertEqual(settings.connectionEvidence(for: "opencode", keys: keys), .detected)
        XCTAssertEqual(settings.connectionEvidence(for: AppSettings.claudeProviderID, keys: keys), .detected)
        XCTAssertNil(settings.connectionEvidence(for: "codex", keys: keys))
        XCTAssertEqual(settings.connectionEvidence(for: "codex", keys: keys, codexInstalled: true), .detected,
                       "an answer given by the caller wins")
        XCTAssertEqual(asked, ["opencode", AppSettings.claudeProviderID, "codex"])
        // Claude Code is detected by the same check as the other CLIs, and by nothing else.
        settings.cliInstallCheck = { id in asked.append(id); return false }
        XCTAssertNil(settings.connectionEvidence(for: AppSettings.claudeProviderID, keys: keys))
        settings.cliInstallCheck = { id in asked.append(id); return id != "codex" }
        XCTAssertEqual(settings.connectionEvidence(for: AppSettings.claudeProviderID, keys: keys), .detected)

        // Nothing is looked up for a provider that is active, configured, hidden or takes no CLI.
        asked = []
        settings.activateAI(model: "codex/gpt-6.3-astra")
        XCTAssertEqual(settings.connectionEvidence(for: "codex", keys: keys), .active)
        settings.markProviderSaved(AppSettings.claudeProviderID)
        XCTAssertEqual(settings.connectionEvidence(for: AppSettings.claudeProviderID, keys: keys), .configured)
        XCTAssertTrue(settings.hideProvider("opencode"))
        XCTAssertNil(settings.connectionEvidence(for: "opencode", keys: keys))
        XCTAssertNil(settings.connectionEvidence(for: "gemini", keys: keys))
        _ = settings.modelMenuSections(keys: keys)
        XCTAssertEqual(asked, [], "no detection on a render when nothing needs it")
    }

    func testBarLooksForANewlyInstalledCLIWhenShownOrActiveAndKeepsHiddenEntriesHidden() {
        let settings = makeSettings()
        settings.activateAI(model: "sonnet")
        var installed: Set<String> = []
        var looked = 0
        settings.cliInstallCheck = { id in looked += 1; return installed.contains(id) }
        XCTAssertTrue(settings.hideProvider("opencode"))
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        defer { panel.hide() }
        func section(_ id: String) -> ModelMenuSection? { panel.model.modelSections.first { $0.id == id } }
        XCTAssertNil(section("codex"))

        // Installed while the app runs (no app restart): nothing announces it and the bar doesn't poll.
        installed = ["codex", "opencode"]
        looked = 0
        XCTAssertNil(section("codex"))
        XCTAssertEqual(looked, 0, "no checking while nothing happens")

        // Shown: the bar looks again, by the same check.
        panel.show()
        XCTAssertEqual(section("codex")?.evidence, .detected)
        XCTAssertNil(section("opencode"), "a hidden entry stays hidden")
        XCTAssertGreaterThan(looked, 0)

        // Shown again while on screen: no second look.
        let afterShow = looked
        panel.show()
        XCTAssertEqual(looked, afterShow)

        // The app becoming active while the bar is on screen looks again.
        installed = []
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertNil(section("codex"))
        XCTAssertGreaterThan(looked, afterShow)

        // Looking changed no connection: nothing activated or saved, the hidden entry still hidden after a restart.
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.savedProviders, [AppSettings.claudeProviderID])
        XCTAssertTrue(settings.isProviderHidden("opencode"))
        XCTAssertTrue(makeSettings().isProviderHidden("opencode"))
    }

    // MARK: Hiding and restoring

    func testHidingAnInactiveProviderKeepsItsDataInBothListsAndSurvivesRestart() {
        let settings = makeSettings()
        settings.activateAI(model: "sonnet")
        XCTAssertEqual(keys.save("sk-test", for: "openai", address: settings.keyAddress(for: .openai)), .done)
        settings.setRememberedModel("gpt-5.4-mini", for: "openai")
        XCTAssertTrue(settings.setBaseURL("http://macmini.local:11434", for: .ollama))
        XCTAssertTrue(ids(settings).contains("openai"))
        let models = settings.providerModels
        let addresses = settings.providerBaseURLs

        XCTAssertTrue(settings.hideProvider("openai"))
        XCTAssertTrue(settings.hideProvider("ollama"))
        XCTAssertTrue(settings.isProviderHidden("openai"))
        XCTAssertNil(settings.connectionEvidence(for: "openai", keys: keys), "the list of connections")
        XCTAssertFalse(ids(settings).contains("openai"), "the bars' menu")
        XCTAssertFalse(ids(settings).contains("ollama"))
        XCTAssertTrue(keys.hasKey(for: "openai", address: settings.keyAddress(for: .openai)), "the key stays")
        XCTAssertEqual(settings.providerModels, models)
        XCTAssertEqual(settings.providerBaseURLs, addresses)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(settings.isAIActivated)

        let reloaded = makeSettings()
        XCTAssertTrue(reloaded.isProviderHidden("openai"))
        XCTAssertNil(reloaded.connectionEvidence(for: "openai", keys: keys))
        XCTAssertFalse(ids(reloaded).contains("openai"))
        XCTAssertEqual(reloaded.providerModels, models)
        XCTAssertEqual(reloaded.providerBaseURLs, addresses)

        // The full catalog still has it; restoring brings it back with its data, without activating or saving it.
        XCTAssertNotNil(ProviderCatalog.entry(id: "openai"))
        reloaded.restoreProvider("openai")
        XCTAssertFalse(reloaded.isProviderHidden("openai"))
        XCTAssertEqual(reloaded.connectionEvidence(for: "openai", keys: keys), .configured)
        XCTAssertTrue(ids(reloaded).contains("openai"))
        XCTAssertFalse(reloaded.savedProviders.contains("openai"))
        XCTAssertEqual(reloaded.model, "sonnet")
        XCTAssertTrue(reloaded.isProviderHidden("ollama"), "only the restored one comes back")
        XCTAssertTrue(makeSettings().connectionEvidence(for: "openai", keys: keys) == .configured, "restored for good")
    }

    func testHidingRefusesTheActiveABusyAndAnUnknownProvider() {
        let settings = makeSettings()
        settings.activateAI(model: "codex/gpt-6.3-astra")
        settings.isConnectionInUse = { $0 == "openai" }

        XCTAssertFalse(settings.hideProvider("codex"), "active")
        XCTAssertFalse(settings.hideProvider("openai"), "a running task uses it")
        XCTAssertFalse(settings.hideProvider("not-a-provider"))
        XCTAssertTrue(settings.hiddenProviders.isEmpty)
        XCTAssertEqual(settings.connectionEvidence(for: "codex", keys: keys), .active)

        XCTAssertTrue(settings.hideProvider(AppSettings.claudeProviderID), "inactive Claude Code may be hidden")
        XCTAssertFalse(ids(settings).contains(AppSettings.claudeProviderID))
    }

    func testTheActiveProviderStaysVisibleEvenIfHiddenEarlier() {
        let settings = makeSettings()
        settings.model = "openai/gpt-5.4-mini"
        XCTAssertTrue(settings.hideProvider("openai"), "not active while AI isn't activated")

        // Activating the same model, without changing it, shows it again and saves it.
        settings.activateAI(model: "openai/gpt-5.4-mini")
        XCTAssertFalse(settings.isProviderHidden("openai"))
        XCTAssertFalse(settings.hiddenProviders.contains("openai"))
        XCTAssertTrue(settings.savedProviders.contains("openai"))
        XCTAssertEqual(settings.connectionEvidence(for: "openai", keys: keys), .active)
        XCTAssertEqual(ids(settings).first { $0 == "openai" }, "openai")

        settings.activateAI(model: "sonnet")
        XCTAssertEqual(settings.connectionEvidence(for: "openai", keys: keys), .configured, "saved, though it has no key")
        XCTAssertEqual(makeSettings().connectionEvidence(for: "openai", keys: keys), .configured, "after a restart")
    }

    func testProviderWithoutAModelKeepsAnEmptySectionThroughHidingAndRestart() {
        let settings = makeSettings()
        settings.activateAI(model: "sonnet")
        XCTAssertTrue(settings.setBaseURL("http://192.168.1.20:1234", for: .lmstudio))
        XCTAssertTrue(settings.setBaseURL("https://llm.example.org/v1", for: .customOpenAI))

        /// The menu lists exactly the providers the list of connections has.
        func assertSameList(_ settings: AppSettings, line: UInt = #line) {
            let listed = ProviderCatalog.entries.map(\.id).filter { settings.connectionEvidence(for: $0, keys: keys) != nil }
            XCTAssertEqual(Set(ids(settings)), Set(listed), line: line)
        }
        func section(_ settings: AppSettings, _ id: String) -> ModelMenuSection? {
            settings.modelMenuSections(keys: keys, codexInstalled: false).first { $0.id == id }
        }

        for id in ["lmstudio", "custom-openai"] {
            XCTAssertEqual(section(settings, id)?.evidence, .configured, id)
            XCTAssertEqual(section(settings, id)?.choices, [], "no model invented: \(id)")
        }
        assertSameList(settings)

        XCTAssertTrue(settings.hideProvider("lmstudio"))
        XCTAssertNil(section(settings, "lmstudio"))
        assertSameList(settings)

        let reloaded = makeSettings()
        XCTAssertNil(section(reloaded, "lmstudio"), "hidden after a restart")
        reloaded.restoreProvider("lmstudio")
        XCTAssertEqual(section(reloaded, "lmstudio")?.choices, [])
        assertSameList(reloaded)

        // An active entry without a model name: listed, still without an empty id.
        reloaded.activateAI(model: "lmstudio/")
        XCTAssertEqual(section(reloaded, "lmstudio")?.evidence, .active)
        XCTAssertEqual(section(reloaded, "lmstudio")?.choices, [])
        assertSameList(reloaded)

        // Once a model is saved for it, it is offered.
        reloaded.setRememberedModel("qwen3-8b", for: "lmstudio")
        XCTAssertEqual(section(reloaded, "lmstudio")?.choices.map(\.id), ["lmstudio/qwen3-8b"])
        XCTAssertEqual(section(makeSettings(), "lmstudio")?.choices.map(\.id), ["lmstudio/qwen3-8b"], "after a restart")
    }

    // MARK: Saving

    func testSavingWithoutActivationRestoresAndPersists() {
        let settings = makeSettings()
        settings.activateAI(model: "sonnet")
        XCTAssertTrue(settings.hideProvider("gemini"))

        settings.markProviderSaved("gemini")
        XCTAssertFalse(settings.isProviderHidden("gemini"))
        XCTAssertEqual(settings.connectionEvidence(for: "gemini", keys: keys), .configured)
        XCTAssertEqual(settings.model, "sonnet", "saving doesn't activate")
        XCTAssertEqual(settings.providerID, AppSettings.claudeProviderID)

        let reloaded = makeSettings()
        XCTAssertEqual(reloaded.connectionEvidence(for: "gemini", keys: keys), .configured)
        XCTAssertTrue(ids(reloaded).contains("gemini"))

        reloaded.markProviderSaved("not-a-provider")
        XCTAssertFalse(reloaded.savedProviders.contains("not-a-provider"))
    }

    func testBrowsingDraftsAndRefusedActivationNeverSaveAProvider() {
        let settings = makeSettings()
        settings.activateAI(model: "sonnet")

        // Browsing the live settings without activating.
        settings.skipAI()
        settings.selectProvider("kimi")
        settings.activateAI(model: "sonnet")
        XCTAssertFalse(settings.savedProviders.contains("kimi"))
        XCTAssertNil(settings.connectionEvidence(for: "kimi", keys: keys))

        // A draft's model and provider.
        let draft = AppSettings.makeInMemoryDraft(copying: settings)
        draft.selectProvider("deepseek")
        draft.model = "openrouter/deepseek/deepseek-v4.1-flash"
        draft.setRememberedModel("x", for: "groq")
        XCTAssertEqual(settings.savedProviders, [AppSettings.claudeProviderID])
        XCTAssertTrue(draft.restoreInMemoryDraft(from: settings))
        XCTAssertEqual(settings.savedProviders, [AppSettings.claudeProviderID])

        // A model the bar refuses (`setupProblem`) isn't activated, so nothing is saved.
        XCTAssertNotNil(settings.setupProblem(forModel: "openai/gpt-5.4-mini", keys: keys))
        XCTAssertFalse(settings.savedProviders.contains("openai"))
        XCTAssertNil(settings.connectionEvidence(for: "openai", keys: keys))
        XCTAssertFalse(makeSettings().savedProviders.contains("openai"))
    }

    // MARK: Both bars

    func testBarMenuFollowsVisibilitySavingRememberedModelKeysAndLanguage() async {
        defaults.set(["openrouter": "moonshotai/kimi-k3"], forKey: "providerModels")
        let settings = makeSettings()
        settings.interfaceLanguage = .english
        settings.activateAI(model: "sonnet")
        // Rebuilding the menu may only look for CLI files; record what it asks.
        var looked: [String] = []
        settings.cliInstallCheck = { looked.append($0); return false }
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        defer { panel.hide() }
        func sections() -> [ModelMenuSection] { panel.model.modelSections }
        func section(_ id: String) -> ModelMenuSection? { sections().first { $0.id == id } }

        XCTAssertEqual(sections().first?.id, AppSettings.claudeProviderID)
        let english = usedEarlierTitle(.openrouter)
        XCTAssertEqual(section("openrouter")?.title, english)

        // Language: the label follows without a restart, and back again.
        settings.interfaceLanguage = .polish
        let polish = usedEarlierTitle(.openrouter)
        XCTAssertNotEqual(polish, english)
        await waitForMenu(panel, "Polish label") { menu in menu.first { $0.id == "openrouter" }?.title == polish }
        settings.interfaceLanguage = .english
        XCTAssertEqual(usedEarlierTitle(.openrouter), english)
        await waitForMenu(panel, "English label again") { menu in menu.first { $0.id == "openrouter" }?.title == english }

        // Rebuilding for the language changed no connection: nothing activated, saved, hidden or checked.
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertEqual(settings.savedProviders, [AppSettings.claudeProviderID])
        XCTAssertTrue(settings.hiddenProviders.isEmpty)
        XCTAssertEqual(section("openrouter")?.evidence, .previouslyUsed, "still unchecked")
        XCTAssertTrue(Set(looked).isSubset(of: ["codex", "opencode"]), "only CLI files were looked for: \(looked)")

        // Hiding and restoring.
        settings.hideProvider("openrouter")
        await waitForMenu(panel, "hidden") { menu in !menu.contains { $0.id == "openrouter" } }
        settings.restoreProvider("openrouter")
        await waitForMenu(panel, "restored") { menu in menu.contains { $0.id == "openrouter" } }

        // Saving without activation, then a model remembered for it without activation.
        settings.markProviderSaved("gemini")
        await waitForMenu(panel, "saved") { menu in menu.first { $0.id == "gemini" }?.evidence == .configured }
        settings.setRememberedModel("gemini-test-model", for: "gemini")
        await waitForMenu(panel, "remembered model") { menu in
            menu.first { $0.id == "gemini" }?.choices.contains { $0.id == "gemini/gemini-test-model" } ?? false
        }

        // A key.
        XCTAssertNil(section("openai"))
        XCTAssertEqual(keys.save("sk-test", for: "openai", address: settings.keyAddress(for: .openai)), .done)
        await waitForMenu(panel, "key") { menu in menu.contains { $0.id == "openai" } }

        // Activation elsewhere (Settings) moves the bar's menu too.
        settings.activateAI(model: "openrouter/moonshotai/kimi-k3")
        await waitForMenu(panel, "activated") { menu in menu.first { $0.id == "openrouter" }?.evidence == .active }
        XCTAssertEqual(section("openrouter")?.title, ModelPreset.openrouter.localizedTitle)
        XCTAssertEqual(section(AppSettings.claudeProviderID)?.evidence, .configured)
    }
}
